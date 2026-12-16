using System.Runtime.InteropServices;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using OpenListDrive.App.State;
using OpenListDrive.App.Views;
using OpenListDrive.Core.Models;
using WinRT.Interop;

namespace OpenListDrive.App;

public sealed partial class MainWindow : Window
{
    private readonly AppCoordinator _coordinator;
    private bool _updatingSites;

    public MainWindow(AppCoordinator coordinator)
    {
        _coordinator = coordinator;
        InitializeComponent();

        ExtendsContentIntoTitleBar = true;
        SetTitleBar(AppTitleBar);
        AppWindow.Resize(new Windows.Graphics.SizeInt32(1240, 780));

        _coordinator.StateChanged += () => DispatcherQueue.TryEnqueue(RefreshChromeState);
        _coordinator.BannerNotification += (msg, isError) => DispatcherQueue.TryEnqueue(() =>
        {
            ToastInfoBar.Title = isError ? "操作提示" : "OpenList Drive";
            ToastInfoBar.Message = msg;
            ToastInfoBar.Severity = isError ? InfoBarSeverity.Error : InfoBarSeverity.Informational;
            ToastInfoBar.IsOpen = true;
        });

        NavView.SelectedItem = NavView.MenuItems[0];
        ContentFrame.Navigate(typeof(FileBrowserPage));
    }

    public void NavigateToTag(string tag)
    {
        var pageType = tag switch
        {
            "files" => typeof(FileBrowserPage),
            "clouddrives" => typeof(CloudDrivesPage),
            "sync" => typeof(SyncManagerPage),
            "transfers" => typeof(TransferCenterPage),
            "shares" => typeof(SharesPage),
            "admin" => typeof(NativeAdminPage),
            "service" => typeof(ServiceLogsPage),
            "settings" => typeof(SettingsPage),
            _ => typeof(FileBrowserPage)
        };
        if (ContentFrame.CurrentSourcePageType != pageType)
        {
            OpenListDrive.Core.Logging.DiagnosticLogger.Shared.Info("Navigation", $"Navigate -> {tag} ({pageType.Name})");
            ContentFrame.Navigate(pageType);
        }
    }

    public void HideToTray()
    {
        var hwnd = WindowNative.GetWindowHandle(this);
        ShowWindow(hwnd, 0); // SW_HIDE
    }

    public void ShowAndFocus()
    {
        var hwnd = WindowNative.GetWindowHandle(this);
        ShowWindow(hwnd, 5); // SW_SHOW
        SetForegroundWindow(hwnd);
        Activate();
    }

    private void RefreshChromeState()
    {
        TitleSyncStatusText.Text = _coordinator.SyncStatusDisplay;
        ApplyTheme(_coordinator.Settings.Theme);

        _updatingSites = true;
        try
        {
            var names = _coordinator.Sites.Select(s => $"{s.Name} ({(s.AuthState == SiteAuthState.Authenticated ? "在线" : "未连接")})").ToList();
            if (SiteSelectorBox.Items.Count != names.Count)
            {
                SiteSelectorBox.ItemsSource = names;
            }
            var idx = _coordinator.Sites.FindIndex(s => s.Id == _coordinator.SelectedSiteId);
            if (idx >= 0 && SiteSelectorBox.SelectedIndex != idx)
                SiteSelectorBox.SelectedIndex = idx;
        }
        finally { _updatingSites = false; }
    }

    private void ApplyTheme(AppThemePreference pref)
    {
        if (Content is FrameworkElement fe)
        {
            fe.RequestedTheme = pref switch
            {
                AppThemePreference.Light => ElementTheme.Light,
                AppThemePreference.Dark => ElementTheme.Dark,
                _ => ElementTheme.Default
            };
        }
    }

    private void NavView_SelectionChanged(NavigationView sender, NavigationViewSelectionChangedEventArgs args)
    {
        if (args.IsSettingsSelected)
        {
            NavigateToTag("settings");
            return;
        }
        if (args.SelectedItemContainer?.Tag is string tag)
            NavigateToTag(tag);
    }

    private void SiteSelectorBox_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_updatingSites || SiteSelectorBox.SelectedIndex < 0 || SiteSelectorBox.SelectedIndex >= _coordinator.Sites.Count)
            return;
        var site = _coordinator.Sites[SiteSelectorBox.SelectedIndex];
        _coordinator.SelectedSiteId = site.Id;
        _ = _coordinator.LoadDirectoryAsync(site.RootPath, recordHistory: false, refresh: false);
    }

    private void OpenInExplorer_Click(object sender, RoutedEventArgs e)
        => _coordinator.OpenPrimaryDriveInExplorer();

    [DllImport("user32.dll")] private static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")] private static extern bool SetForegroundWindow(IntPtr hWnd);
}
