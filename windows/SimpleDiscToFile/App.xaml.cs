//
//  App.xaml.cs
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

using Microsoft.UI.Xaml;
using SimpleDiscToFile.Views;

namespace SimpleDiscToFile
{
    public partial class App : Application
    {
        private Window _window;

        public App() => InitializeComponent();

        protected override void OnLaunched(LaunchActivatedEventArgs args)
        {
            AppSettings.Load();
            _window = new MainWindow();
            _window.Activate();
        }
    }
}
