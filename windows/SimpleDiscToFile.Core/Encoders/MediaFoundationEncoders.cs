//
//  MediaFoundationEncoders.cs
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
using SimpleDiscToFile.Engine;

namespace SimpleDiscToFile.Encoders
{
    /// <summary>ALAC (.m4a)。Windows 標準のエンコーダを使う（macOS 版の AudioToolbox にあたる）</summary>
    public sealed class AlacEncoder : IAudioTrackEncoder
    {
        public string FormatName => "ALAC";
        public string FileExtension => "m4a";

        public void Encode(ArraySegment<byte> pcm, string path, CancellationToken cancellation)
        {
            try
            {
                MediaFoundation.Encode(pcm, path, MediaFoundation.FormatAlac, MediaFoundation.ContainerMpeg4, cancellation);
                AlacFile.Finish(path, pcm);
            }
            catch (Exception e) when (e is COMException or IOException or InvalidDataException or InvalidCastException or DllNotFoundException)
            {
                throw new CDReaderException(CDReaderError.AlacEncodeFailed, inner: e);
            }
        }
    }

    /// <summary>FLAC (.flac)。Windows 標準のエンコーダを使う</summary>
    public sealed class FlacEncoder : IAudioTrackEncoder
    {
        public const string VendorString = "SimpleDiscToFile";
        public string FormatName => "FLAC";
        public string FileExtension => "flac";

        public void Encode(ArraySegment<byte> pcm, string path, CancellationToken cancellation)
        {
            try
            {
                MediaFoundation.Encode(pcm, path, MediaFoundation.FormatFlac, MediaFoundation.ContainerFlac, cancellation);
                FlacMetadata.Finish(path, VendorString, pcm);
            }
            catch (Exception e) when (e is COMException or IOException or InvalidDataException or InvalidCastException or DllNotFoundException)
            {
                throw new CDReaderException(CDReaderError.FlacEncodeFailed, inner: e);
            }
        }
    }

    /// <summary>Media Foundation の Sink Writer で PCM をエンコードする</summary>
    internal static class MediaFoundation
    {
        public static readonly Guid FormatPcm = new("00000001-0000-0010-8000-00aa00389b71");
        public static readonly Guid FormatAlac = new("00006c61-0000-0010-8000-00aa00389b71");
        public static readonly Guid FormatFlac = new("0000f1ac-0000-0010-8000-00aa00389b71");
        public static readonly Guid ContainerMpeg4 = new("dc6cd05d-b9d0-40ef-bd35-fa622c1ab28a");
        public static readonly Guid ContainerFlac = new("31344aa3-05a9-42b5-901b-8e9d4257f75e");

        private static readonly Guid MajorTypeAudio = new("73647561-0000-0010-8000-00aa00389b71");
        private static readonly Guid MajorType = new("48eba18e-f8c9-4687-bf11-0a74c9f96a8f");
        private static readonly Guid Subtype = new("f7e34c9a-42e8-4714-b74b-cb29d72c35e5");
        private static readonly Guid NumChannels = new("37e48bf5-645e-4c5b-89de-ada9e29b696a");
        private static readonly Guid SamplesPerSecond = new("5faeeae7-0290-4c31-9e8a-c534f68d9dba");
        private static readonly Guid AverageBytesPerSecond = new("1aab75c8-cfef-451c-ab95-ac034b8e1731");
        private static readonly Guid BlockAlignment = new("322de230-9eeb-43bd-ab7a-ff412251541d");
        private static readonly Guid BitsPerSample = new("f2deb57f-40fa-4764-aa33-ed4f2d1ff669");
        private static readonly Guid AllSamplesIndependent = new("c9173739-5e56-461c-b713-46fb995cb95f");
        private static readonly Guid TranscodeContainerType = new("150ff23f-4abc-478b-ac4f-e1916fba1cca");

        private const int BytesPerFrame = 4;
        private const int SampleRate = 44100;
        private const int Version = 0x00020070;

        public static void Encode(ArraySegment<byte> pcm, string path, Guid format, Guid container, CancellationToken cancellation)
        {
            Check(MFStartup(Version, 0));
            try
            {
                Check(MFCreateAttributes(out var attributes, 1));
                attributes.SetGUID(TranscodeContainerType, container);
                Check(MFCreateSinkWriterFromURL(path, IntPtr.Zero, attributes, out var writer));
                try
                {
                    writer.AddStream(CreateAudioType(format), out int stream);
                    writer.SetInputMediaType(stream, CreateAudioType(FormatPcm), null);
                    writer.BeginWriting();

                    const int framesPerSample = SampleRate; // 1 秒ずつ渡す
                    int totalFrames = pcm.Count / BytesPerFrame;
                    for (int frame = 0; frame < totalFrames; frame += framesPerSample)
                    {
                        cancellation.ThrowIfCancellationRequested();
                        int count = Math.Min(framesPerSample, totalFrames - frame);
                        WriteSample(writer, stream, pcm, frame, count);
                    }
                    writer.Finalize_();
                }
                finally
                {
                    Marshal.ReleaseComObject(writer); // ファイルを閉じる
                    Marshal.ReleaseComObject(attributes);
                }
            }
            finally
            {
                MFShutdown();
            }
        }

        internal static IMFMediaType CreateAudioType(Guid format)
        {
            Check(MFCreateMediaType(out var type));
            var attributes = (IMFAttributes)type;
            attributes.SetGUID(MajorType, MajorTypeAudio);
            attributes.SetGUID(Subtype, format);
            attributes.SetUINT32(NumChannels, 2);
            attributes.SetUINT32(SamplesPerSecond, SampleRate);
            attributes.SetUINT32(BitsPerSample, 16);
            if (format == FormatPcm)
            {
                attributes.SetUINT32(BlockAlignment, BytesPerFrame);
                attributes.SetUINT32(AverageBytesPerSecond, SampleRate * BytesPerFrame);
                attributes.SetUINT32(AllSamplesIndependent, 1);
            }
            return type;
        }

        private static void WriteSample(IMFSinkWriter writer, int stream, ArraySegment<byte> pcm, int frame, int frameCount)
        {
            int bytes = frameCount * BytesPerFrame;
            Check(MFCreateMemoryBuffer(bytes, out var buffer));
            Check(MFCreateSample(out var sample));
            try
            {
                buffer.Lock(out var pointer, out _, out _);
                Marshal.Copy(pcm.Array, pcm.Offset + frame * BytesPerFrame, pointer, bytes);
                buffer.Unlock();
                buffer.SetCurrentLength(bytes);
                sample.AddBuffer(buffer);
                sample.SetSampleTime(ToTime(frame));
                sample.SetSampleDuration(ToTime(frame + frameCount) - ToTime(frame));
                writer.WriteSample(stream, sample);
            }
            finally
            {
                Marshal.ReleaseComObject(sample);
                Marshal.ReleaseComObject(buffer);
            }
        }

        /// <summary>Media Foundation の時間（100 ナノ秒単位）</summary>
        private static long ToTime(long frame) => frame * 10_000_000 / SampleRate;

        private static void Check(int result) => Marshal.ThrowExceptionForHR(result);

        [DllImport("mfplat.dll")] internal static extern int MFStartup(int version, int flags);
        [DllImport("mfplat.dll")] internal static extern int MFShutdown();
        [DllImport("mfplat.dll")] private static extern int MFCreateAttributes(out IMFAttributes attributes, int initialSize);
        [DllImport("mfplat.dll")] private static extern int MFCreateMediaType(out IMFMediaType type);
        [DllImport("mfplat.dll")] private static extern int MFCreateSample(out IMFSample sample);
        [DllImport("mfplat.dll")] private static extern int MFCreateMemoryBuffer(int maxLength, out IMFMediaBuffer buffer);
        [DllImport("mfreadwrite.dll", CharSet = CharSet.Unicode)]
        private static extern int MFCreateSinkWriterFromURL(string url, IntPtr byteStream, IMFAttributes attributes, out IMFSinkWriter writer);
    }

    // 使うメソッドだけを宣言する。_VtblGap は、使わないメソッドを飛ばすための決まった書き方（_VtblGap{通し番号}_{個数}）

    [ComImport, Guid("2cd2d921-c447-44a7-a13c-4adabfc247e3"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IMFAttributes
    {
        void _VtblGap1_18();
        void SetUINT32([In, MarshalAs(UnmanagedType.LPStruct)] Guid key, int value);
        void _VtblGap2_2();
        void SetGUID([In, MarshalAs(UnmanagedType.LPStruct)] Guid key, [In, MarshalAs(UnmanagedType.LPStruct)] Guid value);
    }

    [ComImport, Guid("44ae0fa8-ea31-4109-8d2e-4cae4997c555"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IMFMediaType { }

    [ComImport, Guid("c40a00f2-b93a-4d80-ae8c-5a1c634f58e4"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IMFSample
    {
        void _VtblGap1_33();
        void SetSampleTime(long time);
        void _VtblGap2_1();
        void SetSampleDuration(long duration);
        void _VtblGap3_2();
        void ConvertToContiguousBuffer(out IMFMediaBuffer buffer);
        void AddBuffer(IMFMediaBuffer buffer);
    }

    [ComImport, Guid("045fa593-8799-42b8-bc8d-8968c6453507"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IMFMediaBuffer
    {
        void Lock(out IntPtr data, out int maxLength, out int currentLength);
        void Unlock();
        void _VtblGap1_1();
        void SetCurrentLength(int length);
    }

    [ComImport, Guid("3137f1cd-fe5e-4805-a5d8-fb477448cb3d"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IMFSinkWriter
    {
        void AddStream(IMFMediaType targetType, out int streamIndex);
        void SetInputMediaType(int streamIndex, IMFMediaType inputType, IMFAttributes encodingParameters);
        void BeginWriting();
        void WriteSample(int streamIndex, IMFSample sample);
        void _VtblGap1_4();
        void Finalize_();
    }
}
