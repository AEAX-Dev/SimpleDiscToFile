//
//  AlacFile.cs
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

using System;
using System.Buffers.Binary;
using System.IO;
using System.Linq;
using System.Text;

namespace SimpleDiscToFile.Encoders
{
    /// <summary>
    /// Windows の ALAC エンコーダが書いた .m4a を仕上げる。
    /// Windows のエンコーダは、曲の最後を 4096 サンプルになるまで無音で埋め、本当の長さをファイルに残さない。
    /// そのままだと曲と曲の間に余計な無音が入るので、最後のパケットを本当の長さのものに差し替え、長さの情報も直す
    /// </summary>
    internal static class AlacFile
    {
        private const int FramesPerPacket = 4096;
        private const int BytesPerFrame = 4;
        private static readonly string[] Containers = { "moov", "trak", "mdia", "minf", "stbl" };

        public static void Finish(string path, ArraySegment<byte> pcm)
        {
            using var file = new FileStream(path, FileMode.Open, FileAccess.ReadWrite, FileShare.None);
            var (mdatStart, mdatSize) = FindBox(file, "mdat");
            var (moovStart, moovSize) = FindBox(file, "moov");
            // 音声データが 1 つにまとまり、その後ろに目次がある形だけを扱う（Windows のエンコーダは必ずこの形で書く）
            if (moovStart < mdatStart + mdatSize || moovSize > int.MaxValue) throw new InvalidDataException("unexpected m4a layout");
            var moov = new byte[moovSize];
            file.Position = moovStart;
            file.ReadExactly(moov);

            uint totalFrames = (uint)(pcm.Count / BytesPerFrame);
            uint lastFrames = (totalFrames - 1) % FramesPerPacket + 1;
            byte[] lastPacket = null;
            if (lastFrames != FramesPerPacket)
            {
                int offset = (int)(totalFrames - lastFrames) * BytesPerFrame;
                lastPacket = MakeUncompressedPacket(pcm.AsSpan(offset, (int)lastFrames * BytesPerFrame));
            }

            using var newMoov = new MemoryStream();
            uint oldLastSize = 0;
            RewriteBoxes(moov, newMoov, totalFrames, lastFrames, lastPacket?.Length, ref oldLastSize);

            long end = mdatStart + mdatSize;
            if (lastPacket != null)
            {
                file.Position = end - oldLastSize;
                file.Write(lastPacket);
                end = file.Position;
                file.Position = mdatStart;
                var size = new byte[4];
                BinaryPrimitives.WriteUInt32BigEndian(size, checked((uint)(end - mdatStart)));
                file.Write(size);
            }
            file.Position = end;
            newMoov.WriteTo(file);
            file.SetLength(file.Position);
        }

        /// <summary>一番外側にあるボックスを探す</summary>
        private static (long Start, long Size) FindBox(FileStream file, string type)
        {
            var header = new byte[8];
            for (long start = 0; start + 8 <= file.Length;)
            {
                file.Position = start;
                file.ReadExactly(header);
                uint size = BinaryPrimitives.ReadUInt32BigEndian(header);
                if (size < 8) break;
                if (Encoding.ASCII.GetString(header, 4, 4) == type) return (start, size);
                start += size;
            }
            throw new InvalidDataException($"{type} not found");
        }

        /// <summary>目次を、長さの情報だけ直しながら書き写す</summary>
        private static void RewriteBoxes(ReadOnlySpan<byte> source, MemoryStream destination, uint totalFrames, uint lastFrames, int? lastPacketSize, ref uint oldLastSize)
        {
            while (source.Length >= 8)
            {
                int size = checked((int)BinaryPrimitives.ReadUInt32BigEndian(source));
                if (size < 8 || size > source.Length) throw new InvalidDataException("broken m4a box");
                string type = Encoding.ASCII.GetString(source.Slice(4, 4));
                var body = source.Slice(8, size - 8).ToArray();
                source = source.Slice(size);

                switch (type)
                {
                    case "mvhd" or "mdhd":
                        BinaryPrimitives.WriteUInt32BigEndian(body.AsSpan(16), totalFrames);
                        break;
                    case "tkhd":
                        BinaryPrimitives.WriteUInt32BigEndian(body.AsSpan(20), totalFrames);
                        break;
                    case "stts": // パケットごとの長さ
                        uint fullPackets = (totalFrames - lastFrames) / FramesPerPacket;
                        body = fullPackets == 0
                            ? BigEndian(0, 1, 1, lastFrames)
                            : BigEndian(0, 2, fullPackets, FramesPerPacket, 1, lastFrames);
                        break;
                    case "stsz": // パケットごとのバイト数
                        uint packets = BinaryPrimitives.ReadUInt32BigEndian(body.AsSpan(8));
                        if (BinaryPrimitives.ReadUInt32BigEndian(body.AsSpan(4)) != 0 || packets != (totalFrames + FramesPerPacket - 1) / FramesPerPacket)
                            throw new InvalidDataException("unexpected packet count");
                        var last = body.AsSpan(body.Length - 4);
                        oldLastSize = BinaryPrimitives.ReadUInt32BigEndian(last);
                        if (lastPacketSize is int newSize) BinaryPrimitives.WriteUInt32BigEndian(last, (uint)newSize);
                        break;
                    case "stss": // 空の stss は「頭出しできる位置がない」という意味になるので、書かない
                        continue;
                }

                long start = destination.Position;
                destination.Write(new byte[4]);
                destination.Write(Encoding.ASCII.GetBytes(type));
                if (Containers.Contains(type)) RewriteBoxes(body, destination, totalFrames, lastFrames, lastPacketSize, ref oldLastSize);
                else destination.Write(body);
                long end = destination.Position;
                destination.Position = start;
                destination.Write(BigEndian((uint)(end - start)));
                destination.Position = end;
            }
        }

        private static byte[] BigEndian(params uint[] values)
        {
            var data = new byte[values.Length * 4];
            for (int i = 0; i < values.Length; i++) BinaryPrimitives.WriteUInt32BigEndian(data.AsSpan(i * 4), values[i]);
            return data;
        }

        /// <summary>サンプル数を明記した、無圧縮の ALAC パケット（4096 サンプルに満たない最後のパケット用）</summary>
        private static byte[] MakeUncompressedPacket(ReadOnlySpan<byte> pcm)
        {
            using var packet = new MemoryStream(pcm.Length + 8);
            ulong bits = 0;
            int bitCount = 0;
            void Put(uint value, int length)
            {
                bits = (bits << length) | value;
                bitCount += length;
                for (; bitCount >= 8; bitCount -= 8) packet.WriteByte((byte)(bits >> (bitCount - 8)));
            }

            Put(1, 3);   // ステレオの組 (CPE)
            Put(0, 4);   // 番号
            Put(0, 12);  // 未使用
            Put(0b1001, 4); // サンプル数あり・下位ビットの分離なし・無圧縮
            Put((uint)(pcm.Length / BytesPerFrame), 32);
            for (int i = 0; i < pcm.Length; i += 2) Put(BinaryPrimitives.ReadUInt16LittleEndian(pcm.Slice(i)), 16);
            Put(7, 3);   // 終わり
            if (bitCount > 0) Put(0, 8 - bitCount);
            return packet.ToArray();
        }
    }
}
