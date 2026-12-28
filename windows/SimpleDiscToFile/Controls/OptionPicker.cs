//
//  OptionPicker.cs
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

using System;
using System.Collections.Generic;
using System.Linq;
using Microsoft.UI.Xaml.Controls;
using SimpleDiscToFile.ViewModels;

namespace SimpleDiscToFile.Controls
{
    /// <summary>
    /// 選択肢をまとめて差し替えられる ComboBox。標準のバインドでは、選択肢を差し替えた瞬間に「未選択」が書き戻されてしまうため、
    /// 利用者が別の選択肢を選んだときだけ Picked で知らせる
    /// </summary>
    public sealed partial class OptionPicker : ComboBox
    {
        private IReadOnlyList<Option> _options = Array.Empty<Option>();

        /// <summary>いま選ばれている値</summary>
        public object Selected { get; private set; }

        public event Action<object> Picked;

        public OptionPicker()
        {
            SelectionChanged += (_, _) =>
            {
                if (SelectedIndex < 0 || SelectedIndex >= _options.Count) return;
                object value = _options[SelectedIndex].Value;
                if (Equals(value, Selected)) return;
                Selected = value;
                Picked?.Invoke(value);
            };
        }

        /// <summary>選択肢と、選ばれている値を表示する（Picked は呼ばない）</summary>
        public void Show(IReadOnlyList<Option> options, object selected)
        {
            Selected = selected;
            if (!_options.SequenceEqual(options))
            {
                _options = options;
                Items.Clear();
                foreach (var option in options) Items.Add(option.Title);
            }
            int index = options.ToList().FindIndex(option => Equals(option.Value, selected));
            if (SelectedIndex != index) SelectedIndex = index;
        }
    }
}
