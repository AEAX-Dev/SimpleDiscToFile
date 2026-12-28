//
//  Option.cs
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

namespace SimpleDiscToFile.ViewModels
{
    /// <summary>選択肢1つ（値と、画面に出す名前）</summary>
    public sealed record Option(object Value, string Title);
}
