using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using OpenListDrive.App.State;
using OpenListDrive.Service;

namespace OpenListDrive.App.Views;

public sealed record AuditRowVm(string Header, string Detail);

public sealed partial class ServiceLogsPage : Page
{
    private readonly AppCoordinator _coordinator = App.Coordinator;

    public ServiceLogsPage()
    {
        InitializeComponent();
        Loaded += (_, _) =>
        {
            _coordinator.StateChanged += OnStateChanged;
            RefreshUi();
        };
        Unloaded += (_, _) => _coordinator.StateChanged -= OnStateChanged;
    }

    private void OnStateChanged() => DispatcherQueue.TryEnqueue(RefreshUi);

    private void RefreshUi()
    {
        var stateText = _coordinator.LocalServiceState switch
        {
            LocalServiceState.Running => "运行中",
            LocalServiceState.Starting => "启动中",
            LocalServiceState.Stopping => "停止中",
            LocalServiceState.Crashed => "异常退出（已自动拉起）",
            _ => "已停止"
        };
        var bind = (_coordinator.Settings.LocalOpenListAllowLan || _coordinator.Settings.EnableLanSharing) ? "0.0.0.0（局域网已开启）" : "127.0.0.1（仅本机）";
        ServiceStatusLine.Text = $"状态：{stateText}  •  内核版本：{_coordinator.InstalledKernelVersion}  •  监听：{bind}:{_coordinator.Settings.LocalOpenListPort}  •  备份数：{_coordinator.DatabaseBackups.Count}";

        lock (_coordinator.LocalServiceLogs)
        {
            LogsTextBox.Text = string.Join(Environment.NewLine, _coordinator.LocalServiceLogs.TakeLast(250));
        }

        AuditLogsList.ItemsSource = _coordinator.AuditLogs.Select(a =>
            new AuditRowVm($"[{a.Timestamp.ToLocalTime():HH:mm:ss}] {a.Category} / {a.Action} ({a.Outcome})",
                $"{a.TargetPath} — {a.Detail}")).ToList();
    }

    private void StartService_Click(object sender, RoutedEventArgs e) => _ = _coordinator.StartLocalOpenListAsync();
    private void RestartService_Click(object sender, RoutedEventArgs e) => _ = _coordinator.RestartLocalOpenListAsync();
    private void StopService_Click(object sender, RoutedEventArgs e) => _ = _coordinator.StopLocalOpenListAsync();
    private void OpenWebAdmin_Click(object sender, RoutedEventArgs e) => _coordinator.OpenWebAdmin();
    private void OpenLogsFolder_Click(object sender, RoutedEventArgs e) => AppCoordinator.OpenPathInExplorer(_coordinator.Container.LogsDirectory);

    private void CopyAdminPwd_Click(object sender, RoutedEventArgs e)
    {
        var pwd = _coordinator.GetLocalAdminPassword();
        if (string.IsNullOrEmpty(pwd)) _coordinator.PostError("尚未生成或保存本地管理员密码");
        else { UiHelpers.CopyToClipboard(pwd); _coordinator.PostInfo("已复制本地管理员密码到剪贴板"); }
    }

    private async void ResetAdminPwd_Click(object sender, RoutedEventArgs e)
    {
        var box = new PasswordBox { PlaceholderText = "输入新管理员密码" };
        var dlg = new ContentDialog
        {
            Title = "重设本地 OpenList 管理员密码",
            Content = box,
            PrimaryButtonText = "确认重设",
            CloseButtonText = "取消",
            XamlRoot = XamlRoot
        };
        if (await dlg.ShowAsync() == ContentDialogResult.Primary && !string.IsNullOrWhiteSpace(box.Password))
            await _coordinator.ResetLocalAdminPasswordAsync(box.Password);
    }

    private async void BackupDb_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            var info = _coordinator.ProcessManager.ConfigManager.CreateBackup("manual");
            await _coordinator.RefreshSnapshotsAsync();
            _coordinator.PostInfo($"备份已创建：{info.BackupName} ({UiHelpers.FormatBytes(info.SizeBytes)})");
        }
        catch (Exception ex) { _coordinator.PostError($"备份失败：{ex.Message}"); }
    }

    private async void CheckKernelUpdate_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            var rel = await _coordinator.KernelUpdateManager.CheckLatestReleaseAsync();
            if (rel is null) { _coordinator.PostInfo("未找到适配当前架构的 Windows 内核版本"); return; }

            var dlg = new ContentDialog
            {
                Title = $"发现 OpenList 内核 {rel.Version}",
                Content = $"当前内核：{_coordinator.InstalledKernelVersion}\n最新版本：{rel.Version}\n升级前将自动备份数据库、校验 SHA-256，并在新内核启动失败时自动回滚。是否立即升级？",
                PrimaryButtonText = "备份并升级",
                CloseButtonText = "暂不升级",
                XamlRoot = XamlRoot
            };
            if (await dlg.ShowAsync() == ContentDialogResult.Primary)
            {
                await _coordinator.KernelUpdateManager.UpgradeKernelWithRollbackAsync(
                    rel, _coordinator.Settings.LocalOpenListPort, _coordinator.Settings.LocalOpenListAllowLan);
                await _coordinator.RefreshSnapshotsAsync();
                _coordinator.PostInfo($"内核已升级至 {rel.Version}");
            }
        }
        catch (Exception ex) { _coordinator.PostError($"内核更新检查/升级失败：{ex.Message}"); }
    }
}
