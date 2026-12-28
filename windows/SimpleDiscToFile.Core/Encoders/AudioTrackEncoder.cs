//
//  AudioTrackEncoder.cs
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

using System;
using System.IO;
using System.Threading;

namespace SimpleDiscToFile.Encoders
{
    /// <summary>44.1kHz / 16-bit / 2ch リニア PCM を音声ファイルへ書き出す</summary>
    public interface IAudioTrackEncoder
    {
        string FormatName { get; }
        string FileExtension { get; }

        void Encode(ArraySegment<byte> pcm, string path, CancellationToken cancellation);
    }

    /// <summary>可逆圧縮の出力フォーマット</summary>
    public enum LosslessFormat { Alac, Flac, FlacForAudio }

    public static class LosslessFormats
    {
        public static string DisplayName(this LosslessFormat format) => format.CreateEncoder().FormatName;

        public static IAudioTrackEncoder CreateEncoder(this LosslessFormat format) => format switch
        {
            LosslessFormat.Alac => new AlacEncoder(),
            LosslessFormat.Flac => new FlacEncoder(),
            _ => new FlacSimpleEncoder()
        };
    }

    /// <summary>無圧縮 WAV（RIFF）</summary>
    public sealed class WavEncoder : IAudioTrackEncoder
    {
        public string FormatName => "WAV";
        public string FileExtension => "wav";

        public void Encode(ArraySegment<byte> pcm, string path, CancellationToken cancellation)
        {
            using (var writer = new BinaryWriter(new FileStream(path, FileMode.Create, FileAccess.Write, FileShare.None, 1 << 16)))
            {
                writer.Write(new[] { 'R', 'I', 'F', 'F' });
                writer.Write((uint)(36 + pcm.Count));
                writer.Write(new[] { 'W', 'A', 'V', 'E', 'f', 'm', 't', ' ' });
                writer.Write(16u);
                writer.Write((ushort)1);  // リニア PCM
                writer.Write((ushort)2);  // ステレオ
                writer.Write(44100u);
                writer.Write(176400u);    // 44100 * 2 * 2
                writer.Write((ushort)4);  // 2 チャンネル * 2 バイト
                writer.Write((ushort)16);
                writer.Write(new[] { 'd', 'a', 't', 'a' });
                writer.Write((uint)pcm.Count);
                writer.Write(pcm.Array, pcm.Offset, pcm.Count);
            }
        }
    }
}
