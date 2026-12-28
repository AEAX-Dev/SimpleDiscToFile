//
//  FlacSimpleEncoder.cs
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

using System;
using System.IO;
using System.Runtime.CompilerServices;
using System.Security.Cryptography;
using System.Threading;
using System.Threading.Tasks;
using SimpleDiscToFile.Engine;

namespace SimpleDiscToFile.Encoders
{
    /// <summary>
    /// 44.1kHz / 16-bit / 2ch 専用の、デコードの軽い FLAC エンコーダ。macOS 版と同じ選び方なので、同じ音声からは同じファイルができる。
    /// LPC なし（SUBFRAME_FIXED 次数 0〜4 のみ）、ステレオ相関なし（L/R 独立）、単一 Rice パーティション
    /// </summary>
    public sealed unsafe class FlacSimpleEncoder : IAudioTrackEncoder
    {
        public const string VendorString = "SimpleDiscToFileEx";
        /// <summary>あとからタグを書き足すときにファイル全体を書き直さずに済むよう確保する PADDING ブロックの大きさ</summary>
        public const int PaddingSize = 2048;

        private const int BlockSize = 4096;
        private const int BytesPerFrame = 4;
        private const int BlocksPerChunk = 64;
        /// <summary>1 ブロック分の出力の上限（無圧縮で入れたときの大きさ＋ヘッダ）</summary>
        private const int MaxBlockBytes = BlockSize * BytesPerFrame + 256;

        private static readonly byte[] Crc8Table = MakeCrc8Table();
        private static readonly ushort[] Crc16Table = MakeCrc16Table();

        public string FormatName => "FLAC (optimized for Hi-Fi)";
        public string FileExtension => "flac";

        private struct Chunk
        {
            public byte[] Data;
            public int Length;
            public int MinFrameSize;
            public int MaxFrameSize;
        }

        public void Encode(ArraySegment<byte> pcm, string path, CancellationToken cancellation)
        {
            if (pcm.Count % BytesPerFrame != 0) throw new CDReaderException(CDReaderError.FlacEncodeFailed);
            int totalSamples = pcm.Count / BytesPerFrame;
            int totalBlocks = (totalSamples + BlockSize - 1) / BlockSize;
            int totalChunks = (totalBlocks + BlocksPerChunk - 1) / BlocksPerChunk;

            // MD5 は、エンコードと並行して計算する
            var md5Task = Task.Run(() =>
            {
                using (var md5 = MD5.Create()) return md5.ComputeHash(pcm.Array, pcm.Offset, pcm.Count);
            });

            int minFrameSize = int.MaxValue, maxFrameSize = 0;
            try
            {
                using (var stream = new FileStream(path, FileMode.Create, FileAccess.Write, FileShare.None, 1 << 16))
                {
                    // 仮のヘッダを書き、最後に同じ長さの確定したヘッダで上書きする
                    FlacMetadata.WriteHeader(stream, MakeStreamInfo(0, 0, totalSamples, new byte[16]), VendorString, PaddingSize);

                    int parallelism = Math.Max(1, Math.Min(Environment.ProcessorCount, 8));
                    var options = new ParallelOptions { CancellationToken = cancellation, MaxDegreeOfParallelism = parallelism };
                    var chunks = new Chunk[parallelism * 2];
                    for (int first = 0; first < totalChunks; first += chunks.Length)
                    {
                        int start = first;
                        int count = Math.Min(chunks.Length, totalChunks - first);
                        Parallel.For(0, count, options, i =>
                        {
                            int block = (start + i) * BlocksPerChunk;
                            chunks[i] = EncodeChunk(pcm, totalSamples, block, Math.Min(block + BlocksPerChunk, totalBlocks), chunks[i].Data);
                        });
                        for (int i = 0; i < count; i++)
                        {
                            stream.Write(chunks[i].Data, 0, chunks[i].Length);
                            minFrameSize = Math.Min(minFrameSize, chunks[i].MinFrameSize);
                            maxFrameSize = Math.Max(maxFrameSize, chunks[i].MaxFrameSize);
                        }
                    }

                    stream.Position = 0;
                    var streamInfo = MakeStreamInfo(totalBlocks == 0 ? 0 : minFrameSize, maxFrameSize, totalSamples, md5Task.GetAwaiter().GetResult());
                    FlacMetadata.WriteHeader(stream, streamInfo, VendorString, PaddingSize);
                }
            }
            catch (IOException e)
            {
                throw new CDReaderException(CDReaderError.FlacEncodeFailed, inner: e);
            }
        }

        private static byte[] MakeStreamInfo(int minFrameSize, int maxFrameSize, long totalSamples, byte[] md5)
        {
            var info = new byte[34];
            void Put(int offset, ulong value, int bytes)
            {
                for (int i = 0; i < bytes; i++) info[offset + i] = (byte)(value >> (8 * (bytes - 1 - i)));
            }
            Put(0, BlockSize, 2);
            Put(2, BlockSize, 2);
            Put(4, (ulong)minFrameSize, 3);
            Put(7, (ulong)maxFrameSize, 3);
            // サンプルレート(20) | チャンネル数-1 (3) | ビット数-1 (5) | 総サンプル数(36)
            Put(10, (44100UL << 44) | (1UL << 41) | (15UL << 36) | (ulong)totalSamples, 8);
            md5.CopyTo(info, 18);
            return info;
        }

        /// <summary>[startBlock, endBlock) を独立してエンコードする</summary>
        /// <param name="reusable">前のチャンクで使ったバッファ（なければ null）</param>
        private static Chunk EncodeChunk(ArraySegment<byte> pcm, int totalSamples, int startBlock, int endBlock, byte[] reusable)
        {
            var chunk = new Chunk { Data = reusable ?? new byte[BlocksPerChunk * MaxBlockBytes], MinFrameSize = int.MaxValue };
            int* left = stackalloc int[BlockSize];
            int* right = stackalloc int[BlockSize];
            uint* folded = stackalloc uint[BlockSize];

            fixed (byte* source = pcm.Array)
            fixed (byte* output = chunk.Data)
            {
                for (int block = startBlock; block < endBlock; block++)
                {
                    int firstSample = block * BlockSize;
                    int count = Math.Min(BlockSize, totalSamples - firstSample);
                    var samples = (short*)(source + pcm.Offset + (long)firstSample * BytesPerFrame);
                    for (int i = 0; i < count; i++)
                    {
                        left[i] = samples[2 * i];
                        right[i] = samples[2 * i + 1];
                    }

                    byte* frame = output + chunk.Length;
                    var writer = new BitWriter(frame);
                    WriteFrameHeader(ref writer, count, block);
                    WriteSubframe(ref writer, left, count, folded);
                    WriteSubframe(ref writer, right, count, folded);
                    writer.AlignToByte();

                    int length = writer.Length;
                    ushort crc = 0;
                    for (int i = 0; i < length; i++) crc = (ushort)((crc << 8) ^ Crc16Table[(crc >> 8) ^ frame[i]]);
                    frame[length] = (byte)(crc >> 8);
                    frame[length + 1] = (byte)crc;
                    length += 2;

                    chunk.Length += length;
                    chunk.MinFrameSize = Math.Min(chunk.MinFrameSize, length);
                    chunk.MaxFrameSize = Math.Max(chunk.MaxFrameSize, length);
                }
            }
            return chunk;
        }

        private static void WriteFrameHeader(ref BitWriter writer, int blockSize, int frameNumber)
        {
            bool isStandardBlock = blockSize == BlockSize;
            writer.Put(0xFFF8, 16);                          // 同期コード、固定ブロック長
            writer.Put(isStandardBlock ? 0xC9u : 0x79u, 8);  // ブロック長、44.1kHz
            writer.Put(0x18, 8);                             // 2ch 独立、16-bit

            // フレーム番号（UTF-8 と同じ形式）
            uint n = (uint)frameNumber;
            if (n < 0x80)
            {
                writer.Put(n, 8);
            }
            else
            {
                int extra = n < 0x800 ? 1 : n < 0x10000 ? 2 : n < 0x200000 ? 3 : 4;
                uint lead = (0xFF00u >> (extra + 1)) & 0xFF;
                writer.Put(lead | (n >> (6 * extra)), 8);
                for (int i = extra - 1; i >= 0; i--) writer.Put(0x80 | ((n >> (6 * i)) & 0x3F), 8);
            }
            if (!isStandardBlock) writer.Put((uint)(blockSize - 1), 16);

            writer.Flush();
            byte crc = 0;
            for (int i = 0; i < writer.Length; i++) crc = Crc8Table[crc ^ writer.Start[i]];
            writer.Put(crc, 8);
        }

        /// <summary>1 チャンネル分を、CONSTANT / FIXED (次数 0〜4) / VERBATIM のうちいちばん小さい形で書く</summary>
        private static void WriteSubframe(ref BitWriter writer, int* samples, int count, uint* folded)
        {
            int equal = 1;
            while (equal < count && samples[equal] == samples[0]) equal++;
            if (equal == count)
            {
                writer.Put(0, 8); // CONSTANT
                writer.Put((ushort)samples[0], 16);
                return;
            }

            int order = SelectOrder(samples, count);
            int residualCount = count - order;
            ulong sum = FoldResiduals(samples, count, order, folded);
            int parameter = SelectRiceParameter(folded, residualCount, sum, out ulong riceBits);

            if ((ulong)(8 + order * 16) + riceBits >= (ulong)(8 + count * 16))
            {
                writer.Put(0b0000_0010, 8); // VERBATIM
                for (int i = 0; i < count; i++) writer.Put((ushort)samples[i], 16);
                return;
            }

            writer.Put((uint)((0b001000 | order) << 1), 8); // FIXED
            for (int i = 0; i < order; i++) writer.Put((ushort)samples[i], 16);
            // 符号化方式(2) + パーティション次数 0 (4) + Rice パラメータ(4 か 5)
            if (parameter > 14) writer.Put((1u << 9) | (uint)parameter, 11);
            else writer.Put((uint)parameter, 10);

            uint mask = (1u << parameter) - 1;
            for (int i = 0; i < residualCount; i++)
            {
                uint value = folded[i];
                uint quotient = value >> parameter;
                while (quotient >= 32)
                {
                    writer.Put(0, 32);
                    quotient -= 32;
                }
                writer.Put(1, (int)quotient + 1);
                if (parameter > 0) writer.Put(value & mask, parameter);
            }
        }

        /// <summary>予測誤差の絶対値の合計がいちばん小さい次数を選ぶ</summary>
        private static int SelectOrder(int* samples, int count)
        {
            long e0 = 0, e1 = 0, e2 = 0, e3 = 0, e4 = 0;
            int p0 = 0, p1 = 0, p2 = 0, p3 = 0;
            for (int i = 0; i < count; i++)
            {
                int d0 = samples[i];
                int d1 = d0 - p0;
                int d2 = d1 - p1;
                int d3 = d2 - p2;
                int d4 = d3 - p3;
                e0 += Math.Abs(d0);
                if (i >= 1) e1 += Math.Abs(d1); else d1 = 0;
                if (i >= 2) e2 += Math.Abs(d2); else d2 = 0;
                if (i >= 3) e3 += Math.Abs(d3); else d3 = 0;
                if (i >= 4) e4 += Math.Abs(d4);
                p0 = d0;
                p1 = d1;
                p2 = d2;
                p3 = d3;
            }

            int maxOrder = Math.Min(4, count - 1);
            int order = 0;
            long best = e0;
            if (maxOrder >= 1 && e1 < best) { best = e1; order = 1; }
            if (maxOrder >= 2 && e2 < best) { best = e2; order = 2; }
            if (maxOrder >= 3 && e3 < best) { best = e3; order = 3; }
            if (maxOrder >= 4 && e4 < best) order = 4;
            return order;
        }

        /// <summary>予測誤差を、符号を最下位ビットに移した 0 以上の数にして folded に入れ、合計を返す</summary>
        private static ulong FoldResiduals(int* s, int count, int order, uint* folded)
        {
            ulong sum = 0;
            for (int i = order; i < count; i++)
            {
                int r = order switch
                {
                    0 => s[i],
                    1 => s[i] - s[i - 1],
                    2 => s[i] - 2 * s[i - 1] + s[i - 2],
                    3 => s[i] - 3 * s[i - 1] + 3 * s[i - 2] - s[i - 3],
                    _ => s[i] - 4 * s[i - 1] + 6 * s[i - 2] - 4 * s[i - 3] + s[i - 4]
                };
                uint value = (uint)((r << 1) ^ (r >> 31));
                folded[i - order] = value;
                sum += value;
            }
            return sum;
        }

        /// <summary>平均値から見積もった Rice パラメータの前後 1 つずつを試し、いちばん小さくなるものを選ぶ</summary>
        private static int SelectRiceParameter(uint* folded, int count, ulong sum, out ulong bestBits)
        {
            int estimate = 0;
            for (ulong mean = sum / (ulong)count; mean > 1; mean >>= 1) estimate++;
            estimate = Math.Min(30, estimate);

            int best = 0;
            bestBits = ulong.MaxValue;
            for (int k = Math.Max(0, estimate - 1); k <= Math.Min(30, estimate + 1); k++)
            {
                ulong bits = (ulong)(2 + 4 + (k <= 14 ? 4 : 5)) + (ulong)count * (ulong)(1 + k);
                for (int i = 0; i < count; i++) bits += folded[i] >> k;
                if (bits < bestBits)
                {
                    bestBits = bits;
                    best = k;
                }
            }
            return best;
        }

        /// <summary>上位ビットから順に詰めて書く</summary>
        private struct BitWriter
        {
            public readonly byte* Start;
            private byte* _next;
            private ulong _bits;
            private int _count;

            public BitWriter(byte* start)
            {
                Start = start;
                _next = start;
                _bits = 0;
                _count = 0;
            }

            /// <summary>書き終わったバイト数（Flush か AlignToByte の後で使う）</summary>
            public int Length => (int)(_next - Start);

            /// <param name="length">1〜32</param>
            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            public void Put(uint value, int length)
            {
                if (_count + length > 64) Flush();
                _bits = (_bits << length) | value;
                _count += length;
            }

            public void Flush()
            {
                while (_count >= 8)
                {
                    _count -= 8;
                    *_next++ = (byte)(_bits >> _count);
                }
            }

            public void AlignToByte()
            {
                int remainder = _count % 8;
                if (remainder > 0) Put(0, 8 - remainder);
                Flush();
            }
        }

        private static byte[] MakeCrc8Table()
        {
            var table = new byte[256];
            for (int i = 0; i < 256; i++)
            {
                int crc = i;
                for (int bit = 0; bit < 8; bit++) crc = (crc & 0x80) != 0 ? (crc << 1) ^ 0x07 : crc << 1;
                table[i] = (byte)crc;
            }
            return table;
        }

        private static ushort[] MakeCrc16Table()
        {
            var table = new ushort[256];
            for (int i = 0; i < 256; i++)
            {
                int crc = i << 8;
                for (int bit = 0; bit < 8; bit++) crc = (crc & 0x8000) != 0 ? (crc << 1) ^ 0x8005 : crc << 1;
                table[i] = (ushort)crc;
            }
            return table;
        }
    }
}
