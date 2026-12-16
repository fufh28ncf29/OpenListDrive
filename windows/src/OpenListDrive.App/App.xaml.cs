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

    public App()
    {
        InitializeComponent();
        Coordinator = new AppCoordinator();
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        MainAppWindow = new MainWindow(Coordinator);
        MainAppWindow.Closed += OnMainWindowClosed;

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

    private void OnMainWindowClosed(object sender, WindowEventArgs args)
    {
        if (!_isExiting && Coordinator.Settings.KeepRunningWhenWindowClosed)
        {
            // Keep sync engine, CFAPI provider, WinFsp drives, and local openlist.exe running in system tray!
            args.Handled = true;
            MainAppWindow?.HideToTray();
        }
    }

    public void ExitApplicationCompletely()
    {
        _isExiting = true;
        _tray?.Dispose();
        Coordinator.ShutdownAsync().GetAwaiter().GetResult();
        MainAppWindow?.DispatcherQueue.TryEnqueue(() =>
        {
            MainAppWindow.Close();
            Exit();
        });
    }
}
