using System.Runtime.InteropServices;
using OpenListDrive.CloudFiles;
using OpenListDrive.Core.Storage;
using OpenListDrive.Service;
using OpenListDrive.Shell;

namespace OpenListDrive.App;

/// <summary>
/// Custom entry point supporting:
/// 1. Fast (<5ms) `--shell-action <Verb> <Path>` Explorer IPC forwarding without launching a second GUI instance
/// 2. `--uninstall-cleanup` invoked by Inno Setup on uninstall to cleanly unregister CFAPI sync roots,
///    Explorer context menus, and HKCU auto-start WITHOUT ever touching user files!
/// 3. Standard WinUI 3 desktop startup (`--background` starts minimized in system tray).
/// </summary>
public static class Program
{
    public static bool StartMinimizedToTray { get; private set; }

    [STAThread]
    public static void Main(string[] args)
    {
        // 1. Fast Explorer Context Menu IPC dispatch (zero blocking inside explorer.exe!)
        if (args.Length >= 2 && args[0].Equals("--shell-action", StringComparison.OrdinalIgnoreCase))
        {
            if (Enum.TryParse<ShellVerbAction>(args[1], ignoreCase: true, out var action))
            {
                var targetPath = args.Length >= 3 ? args[2] : "";
                var sent = ShellIpcBridge.SendCommandAsync(new ShellCommandMessage(action, targetPath, DateTimeOffset.UtcNow))
                    .GetAwaiter().GetResult();
                if (sent) return;
                // If main app is not running yet, queue action and launch normally
                App.PendingInitialShellAction = new ShellCommandMessage(action, targetPath, DateTimeOffset.UtcNow);
            }
        }

        // 2. Clean uninstall hook (never deletes user data or unuploaded files!)
        if (args.Any(a => a.Equals("--uninstall-cleanup", StringComparison.OrdinalIgnoreCase)))
        {
            RunUninstallCleanup();
            return;
        }

        StartMinimizedToTray = args.Any(a => a.Equals("--background", StringComparison.OrdinalIgnoreCase));

        WinRT.ComWrappersSupport.InitializeComWrappers();
        Microsoft.UI.Xaml.Application.Start(p =>
        {
            var ctx = new Microsoft.UI.Dispatching.DispatcherQueueSynchronizationContext(
                Microsoft.UI.Dispatching.DispatcherQueue.GetForCurrentThread());
            SynchronizationContext.SetSynchronizationContext(ctx);
            _ = new App();
        });
    }

    private static void RunUninstallCleanup()
    {
        try
        {
            ExplorerCommandRegistry.UnregisterForCurrentUser();
            WindowsAutoStartManager.SetEnabled(false);

            var container = new AppDataContainer();
            if (File.Exists(container.DatabasePath))
            {
                using var db = new MetadataDatabase(container.DatabasePath);
                var roots = db.FetchCloudSyncRootsAsync().GetAwaiter().GetResult();
                var mgr = new CloudSyncRootManager();
                foreach (var root in roots)
                    mgr.UnregisterSyncRoot(root);
            }
        }
        catch { }
    }
}
