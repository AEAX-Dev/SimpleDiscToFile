//
//  FlacMetadata.cs
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Security.Cryptography;
using System.Text;

namespace SimpleDiscToFile.Encoders
{
    /// <summary>FLAC のメタデータブロック（音声フレームより前の部分）を作る・書き換える</summary>
    public static class FlacMetadata
    {
        private const byte StreamInfo = 0;
        private const byte Padding = 1;
        private const byte VorbisComment = 4;
        private static readonly byte[] Magic = { 0x66, 0x4C, 0x61, 0x43 }; // "fLaC"

        /// <summary>VORBIS_COMMENT ブロックの本体（vendor 文字列だけで、コメントは 0 件）</summary>
        public static byte[] MakeVorbisComment(string vendor)
        {
            var name = Encoding.UTF8.GetBytes(vendor);
            return BitConverter.GetBytes(name.Length).Concat(name).Concat(new byte[4]).ToArray();
        }

        public static void WriteMagic(Stream stream) => stream.Write(Magic, 0, 4);

        public static void WriteBlock(Stream stream, byte type, byte[] payload, bool isLast)
        {
            stream.WriteByte((byte)(type | (isLast ? 0x80 : 0)));
            stream.WriteByte((byte)(payload.Length >> 16));
            stream.WriteByte((byte)(payload.Length >> 8));
            stream.WriteByte((byte)payload.Length);
            stream.Write(payload, 0, payload.Length);
        }

        /// <summary>
        /// Windows のエンコーダが書いたファイルを仕上げる。vendor 文字列を設定し、
        /// 音声の MD5（再生ソフトや flac -t での破損チェックに使われる）が空なら書き込む
        /// </summary>
        public static void Finish(string path, string vendor, ArraySegment<byte> pcm)
        {
            string finishedPath = path + ".tmp";
            using (var source = File.OpenRead(path))
            {
                var blocks = ReadBlocks(source);
                var streamInfo = blocks[0].Payload;
                if (streamInfo.Skip(18).All(b => b == 0))
                {
                    using (var md5 = MD5.Create()) md5.ComputeHash(pcm.Array, pcm.Offset, pcm.Count).CopyTo(streamInfo, 18);
                }
                blocks.RemoveAll(b => b.Type == VorbisComment);
                blocks.Insert(1, (VorbisComment, MakeVorbisComment(vendor)));

                using (var destination = File.Create(finishedPath))
                {
                    WriteMagic(destination);
                    for (int i = 0; i < blocks.Count; i++) WriteBlock(destination, blocks[i].Type, blocks[i].Payload, i == blocks.Count - 1);
                    source.CopyTo(destination, 1 << 20);
                }
            }
            File.Delete(path);
            File.Move(finishedPath, path);
        }

        /// <summary>メタデータブロックをすべて読む。読み終わったあとの位置は、最初の音声フレームになる</summary>
        public static List<(byte Type, byte[] Payload)> ReadBlocks(Stream stream)
        {
            if (!ReadExactly(stream, 4).SequenceEqual(Magic)) throw new InvalidDataException("not a FLAC file");
            var blocks = new List<(byte Type, byte[] Payload)>();
            bool isLast;
            do
            {
                var header = ReadExactly(stream, 4);
                isLast = (header[0] & 0x80) != 0;
                blocks.Add(((byte)(header[0] & 0x7F), ReadExactly(stream, (header[1] << 16) | (header[2] << 8) | header[3])));
            } while (!isLast);
            if (blocks[0].Type != StreamInfo || blocks[0].Payload.Length != 34) throw new InvalidDataException("STREAMINFO not found");
            return blocks;
        }

        private static byte[] ReadExactly(Stream stream, int count)
        {
            var data = new byte[count];
            for (int done = 0; done < count;)
            {
                int read = stream.Read(data, done, count - done);
                if (read == 0) throw new EndOfStreamException();
                done += read;
            }
            return data;
        }

        /// <summary>STREAMINFO・VORBIS_COMMENT・PADDING だけのヘッダを書く</summary>
        public static void WriteHeader(Stream stream, byte[] streamInfo, string vendor, int paddingSize)
        {
            WriteMagic(stream);
            WriteBlock(stream, StreamInfo, streamInfo, false);
            WriteBlock(stream, VorbisComment, MakeVorbisComment(vendor), false);
            WriteBlock(stream, Padding, new byte[paddingSize], true);
        }
    }
}
