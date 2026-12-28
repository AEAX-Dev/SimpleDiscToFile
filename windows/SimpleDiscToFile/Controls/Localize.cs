//
//  Localize.cs
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

using System;
using System.Collections.Generic;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace SimpleDiscToFile.Controls
{
    /// <summary>XAML で c:Localize.Text="日本語の文言" と書くと、選ばれている言語の文言を表示し、言語を変えるとその場で切り替わる</summary>
    public static class Localize
    {
        public static readonly DependencyProperty TextProperty = DependencyProperty.RegisterAttached(
            "Text", typeof(string), typeof(Localize), new PropertyMetadata(null, OnTextChanged));

        public static string GetText(DependencyObject element) => (string)element.GetValue(TextProperty);
        public static void SetText(DependencyObject element, string value) => element.SetValue(TextProperty, value);

        private static readonly List<WeakReference<DependencyObject>> Elements = new();

        static Localize()
        {
            Loc.Instance.PropertyChanged += (_, _) =>
            {
                Elements.RemoveAll(reference => !reference.TryGetTarget(out DependencyObject _));
                foreach (var reference in Elements)
                    if (reference.TryGetTarget(out var element)) Apply(element);
            };
        }

        private static void OnTextChanged(DependencyObject element, DependencyPropertyChangedEventArgs e)
        {
            if (e.OldValue == null) Elements.Add(new WeakReference<DependencyObject>(element));
            Apply(element);
        }

        private static void Apply(DependencyObject element)
        {
            string text = Loc.T(GetText(element));
            switch (element)
            {
                case TextBlock block: block.Text = text; break;
                case InfoBar bar: bar.Message = text; break;
                case ContentControl control: control.Content = text; break;
                default: throw new NotSupportedException(element.GetType().Name);
            }
        }
    }
}
