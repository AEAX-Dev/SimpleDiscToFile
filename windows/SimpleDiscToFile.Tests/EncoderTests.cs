//
//  EncoderTests.cs
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using SimpleDiscToFile.Encoders;

namespace SimpleDiscToFile.Tests
{
    /// <summary>書き出したファイルを Windows の標準機能で復号し、元の音声と 1 バイトも違わないことを確かめる</summary>
    [TestClass]
    public sealed class EncoderTests : IDisposable
    {
        private const int SectorFrames = 588;
        private readonly TempFolder _folder = new();
        public void Dispose() => _folder.Dispose();

        private static byte[] MakePcm(string kind, int frames)
        {
            var random = new Random(1);
            var samples = new short[frames * 2];
            for (int i = 0; i < frames; i++)
            {
                (samples[i * 2], samples[i * 2 + 1]) = kind switch
                {
                    "silence" => ((short)0, (short)0),
                    "noise" => ((short)random.Next(-32768, 32768), (short)random.Next(-32768, 32768)),
                    "square" => i / 50 % 2 == 0 ? (short.MaxValue, short.MinValue) : (short.MinValue, short.MaxValue),
                    "ramp" => ((short)(i * 7), (short)(-i * 3)),
                    // 音楽に近い波形。左右で少し違い、途中に無音がある
                    _ => i / 20000 % 3 == 2 ? ((short)0, (short)0)
                        : ((short)(12000 * Math.Sin(i * 0.05) + 6000 * Math.Sin(i * 0.013) + random.Next(-40, 40)),
                           (short)(11000 * Math.Sin(i * 0.05 + 0.3) + random.Next(-40, 40)))
                };
            }
            return MemoryMarshal.AsBytes(samples.AsSpan()).ToArray();
        }

        private string Encode(IAudioTrackEncoder encoder, byte[] pcm)
        {
            string path = _folder.File($"音声 {Guid.NewGuid():N}.{encoder.FileExtension}");
            // 前後に余計なデータのある配列の一部を渡しても、指定した範囲だけを書く
            var padded = new byte[8].Concat(pcm).Concat(new byte[12]).ToArray();
            encoder.Encode(new ArraySegment<byte>(padded, 8, pcm.Length), path, CancellationToken.None);
            return path;
        }

        private static IEnumerable<object[]> Cases() =>
            from format in Enum.GetValues<LosslessFormat>()
            from kind in new[] { "silence", "noise", "square", "ramp", "music" }
            // 1 セクタ、4096 の前後、1 秒ちょうど、約 10 秒
            from sectors in new[] { 1, 6, 7, 75, 751 }
            select new object[] { format, kind, sectors };

        [TestMethod]
        [DynamicData(nameof(Cases))]
        public void DecodesToTheSameAudio(LosslessFormat format, string kind, int sectors)
        {
            var pcm = MakePcm(kind, sectors * SectorFrames);
            var decoded = Decoder.Decode(Encode(format.CreateEncoder(), pcm));
            Assert.AreEqual(pcm.Length, decoded.Length, "長さ");
            Assert.IsTrue(pcm.AsSpan().SequenceEqual(decoded), "中身");
        }

        [TestMethod]
        [DataRow(LosslessFormat.Flac, FlacEncoder.VendorString)]
        [DataRow(LosslessFormat.FlacForAudio, FlacSimpleEncoder.VendorString)]
        public void FlacHeader(LosslessFormat format, string vendor)
        {
            var pcm = MakePcm("music", 100 * SectorFrames);
            using var file = File.OpenRead(Encode(format.CreateEncoder(), pcm));
            var blocks = FlacMetadata.ReadBlocks(file);
            var info = blocks[0].Payload;
            CollectionAssert.AreEqual(MD5.HashData(pcm), info.Skip(18).ToArray());
            long totalFrames = ((long)(info[13] & 0x0F) << 32) | ((uint)info[14] << 24) | ((uint)info[15] << 16) | ((uint)info[16] << 8) | info[17];
            Assert.AreEqual(100 * SectorFrames, totalFrames);
            CollectionAssert.AreEqual(FlacMetadata.MakeVorbisComment(vendor), blocks.Single(b => b.Type == 4).Payload);
            Assert.AreEqual(0xFF, file.ReadByte());
            Assert.AreEqual(0xF8, file.ReadByte() & 0xFE);
        }

        /// <summary>FLACSimpleEncoder は「STREAMINFO → VORBIS_COMMENT → PADDING (2KB)」の順に書く</summary>
        [TestMethod]
        public void SimpleFlacBlockOrder()
        {
            using var file = File.OpenRead(Encode(new FlacSimpleEncoder(), MakePcm("ramp", 4410)));
            var blocks = FlacMetadata.ReadBlocks(file);
            CollectionAssert.AreEqual(new byte[] { 0, 4, 1 }, blocks.Select(b => b.Type).ToArray());
            CollectionAssert.AreEqual(new byte[2048], blocks[2].Payload);
        }

        [TestMethod]
        public void Wav()
        {
            var pcm = MakePcm("ramp", SectorFrames);
            var file = File.ReadAllBytes(Encode(new WavEncoder(), pcm));
            Assert.AreEqual("RIFF", Encoding.ASCII.GetString(file, 0, 4));
            Assert.AreEqual(file.Length - 8, BitConverter.ToInt32(file, 4));
            Assert.AreEqual(pcm.Length, BitConverter.ToInt32(file, 40));
            CollectionAssert.AreEqual(pcm, file.Skip(44).ToArray());
        }

        [TestMethod]
        public void StopsWhenCancelled()
        {
            foreach (var format in Enum.GetValues<LosslessFormat>())
                Assert.Throws<OperationCanceledException>(() =>
                    format.CreateEncoder().Encode(new byte[44100 * 4 * 3], _folder.File($"{format}.tmp"), new CancellationToken(true)));
        }
    }

    /// <summary>Media Foundation の Source Reader で音声ファイルを PCM に戻す</summary>
    internal static class Decoder
    {
        private const int FirstAudioStream = unchecked((int)0xFFFFFFFD);
        private const int EndOfStream = 2;

        public static byte[] Decode(string path)
        {
            Marshal.ThrowExceptionForHR(MediaFoundation.MFStartup(0x00020070, 0));
            try
            {
                Marshal.ThrowExceptionForHR(MFCreateSourceReaderFromURL(path, IntPtr.Zero, out var reader));
                try
                {
                    reader.SetCurrentMediaType(FirstAudioStream, IntPtr.Zero, MediaFoundation.CreateAudioType(MediaFoundation.FormatPcm));
                    using var pcm = new MemoryStream();
                    while (true)
                    {
                        reader.ReadSample(FirstAudioStream, 0, out _, out int flags, out _, out var sample);
                        if (sample != null)
                        {
                            sample.ConvertToContiguousBuffer(out var buffer);
                            buffer.Lock(out var data, out _, out int length);
                            var bytes = new byte[length];
                            Marshal.Copy(data, bytes, 0, length);
                            buffer.Unlock();
                            pcm.Write(bytes);
                            Marshal.ReleaseComObject(buffer);
                            Marshal.ReleaseComObject(sample);
                        }
                        if ((flags & EndOfStream) != 0) return pcm.ToArray();
                    }
                }
                finally
                {
                    Marshal.ReleaseComObject(reader);
                }
            }
            finally
            {
                MediaFoundation.MFShutdown();
            }
        }

        [DllImport("mfreadwrite.dll", CharSet = CharSet.Unicode)]
        private static extern int MFCreateSourceReaderFromURL(string url, IntPtr attributes, out IMFSourceReader reader);

        [ComImport, Guid("70ae66f2-c809-4e4f-8915-bdcb406b7993"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IMFSourceReader
        {
            void _VtblGap1_4();
            void SetCurrentMediaType(int stream, IntPtr reserved, IMFMediaType type);
            void SetCurrentPosition(IntPtr format, IntPtr position);
            void ReadSample(int stream, int controlFlags, out int actualStream, out int flags, out long time, out IMFSample sample);
        }
    }
}
