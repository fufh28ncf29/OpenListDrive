using Microsoft.UI.Xaml;
using OpenListDrive.App.State;
using OpenListDrive.App.Tray;
using OpenListDrive.Shell;

namespace OpenListDrive.App;

public partial class App : Application
{
    public static ShellCommandMessage? PendingInitialShellAction { get; set; }
    public static AppCoordinator Coordinator { get; private set; } = null!;
    public static MainWindow? MainAppWindow { get; private set; }

    private SystemTrayController? _tray;
    private bool _isExiting;
    private bool _closePromptOpen;

    public App()
    {
        InitializeComponent();
        Coordinator = new AppCoordinator();
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        MainAppWindow = new MainWindow(Coordinator);
        MainAppWindow.AppWindow.Closing += OnMainWindowClosing;

        _tray = new SystemTrayController(
            Coordinator,
            onShowWindow: ShowMainWindow,
            onOpenSettings: () =>
            {
                ShowMainWindow();
                MainAppWindow?.NavigateToTag("settings");
            },
            onExitCompletely: ExitApplicationCompletely);
        _tray.Initialize();

        if (!Program.StartMinimizedToTray)
        {
            MainAppWindow.Activate();
        }

        _ = Task.Run(async () =>
        {
            await Coordinator.BootstrapAsync();
            if (PendingInitialShellAction is { } pending)
            {
                PendingInitialShellAction = null;
                await Coordinator.HandleShellCommandAsync(pending);
            }
        });
    }

    public void ShowMainWindow()
    {
        MainAppWindow?.DispatcherQueue.TryEnqueue(() =>
        {
            MainAppWindow.ShowAndFocus();
        });
    }

    private void OnMainWindowClosing(Microsoft.UI.Windowing.AppWindow sender, Microsoft.UI.Windowing.AppWindowClosingEventArgs args)
    {
        if (_isExiting) return;
        args.Cancel = true;

        if (_closePromptOpen || MainAppWindow is null) return;
        _closePromptOpen = true;

        MainAppWindow.DispatcherQueue.TryEnqueue(async () =>
        {
            try
            {
                var dlg = new Microsoft.UI.Xaml.Controls.ContentDialog
                {
                    Title = "关闭 OpenList Drive",
                    Content = "请选择关闭方式：\n• 后台运行：最小化到系统托盘，保持云盘、虚拟磁盘、同步与本地 OpenList 服务运行（再次点击应用图标会直接唤起此窗口，不会发生端口冲突）。\n• 完全关闭：立即停止同步、安全卸载虚拟磁盘并彻底结束本地 OpenList 进程（释放 5244 端口）。",
                    PrimaryButtonText = "后台运行（最小化到托盘）",
                    SecondaryButtonText = "完全关闭全部进程",
                    CloseButtonText = "取消",
                    DefaultButton = Microsoft.UI.Xaml.Controls.ContentDialogButton.Primary,
                    XamlRoot = MainAppWindow.Content.XamlRoot
                };
                var res = await dlg.ShowAsync();
                if (res == Microsoft.UI.Xaml.Controls.ContentDialogResult.Primary)
                {
                    MainAppWindow.HideToTray();
                }
                else if (res == Microsoft.UI.Xaml.Controls.ContentDialogResult.Secondary)
                {
                    ExitApplicationCompletely();
                }
            }
            catch
            {
                MainAppWindow?.HideToTray();
            }
            finally
            {
                _closePromptOpen = false;
            }
        });
    }

    public void ExitApplicationCompletely()
    {
        if (_isExiting) return;
        _isExiting = true;
        _ = Task.Run(async () =>
        {
            try { _tray?.Dispose(); } catch { }
            try { await Coordinator.ShutdownAsync(); } catch { }
            MainAppWindow?.DispatcherQueue.TryEnqueue(() =>
            {
                try { MainAppWindow.Close(); } catch { }
                Exit();
                Environment.Exit(0);
            });
            await Task.Delay(1500);
            Environment.Exit(0);
        });
    }
}
