using System.Diagnostics;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using OpenListDrive.App.State;
using OpenListDrive.Core.Models;
using Windows.UI;

namespace OpenListDrive.App.Views;

public sealed record TransferRowVm(
    TransferTaskRecord Task,
    string OriginLabel,
    SolidColorBrush OriginBrush,
    string Title,
    string StatusBadge,
    double Percent,
    bool IsCloudCommitting,
    string RouteInfo,
    string SpeedAndEta);

public sealed record CloudActivityRowVm(
    string OriginShort,
    SolidColorBrush OriginBrush,
    string Action,
    string Detail,
    string TimeText);

public sealed partial class TransferCenterPage : Page
{
    private readonly AppCoordinator _coordinator = App.Coordinator;

    private static readonly SolidColorBrush CfApiBrush = new(Color.FromArgb(255, 0, 120, 212));      // Fluent Blue
    private static readonly SolidColorBrush WinFspBrush = new(Color.FromArgb(255, 116, 77, 169));    // Fluent Purple
    private static readonly SolidColorBrush BrowserBrush = new(Color.FromArgb(255, 45, 125, 154));   // Teal
    private static readonly SolidColorBrush SyncBrush = new(Color.FromArgb(255, 16, 124, 16));       // Green
    private static readonly SolidColorBrush ShellBrush = new(Color.FromArgb(255, 196, 108, 22));     // Amber

    public TransferCenterPage()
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

    private void Filter_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (IsLoaded) RefreshUi();
    }

    private static SolidColorBrush GetOriginBrush(TransferOrigin origin) => origin switch
    {
        TransferOrigin.CloudFilesApi => CfApiBrush,
        TransferOrigin.WinFspVirtualDisk => WinFspBrush,
        TransferOrigin.FolderSync => SyncBrush,
        TransferOrigin.ShellMenu => ShellBrush,
        _ => BrowserBrush
    };

    private static string GetOriginShort(TransferOrigin origin) => origin switch
    {
        TransferOrigin.CloudFilesApi => "CFAPI",
        TransferOrigin.WinFspVirtualDisk => "WinFsp",
        TransferOrigin.FolderSync => "目录同步",
        TransferOrigin.ShellMenu => "右键",
        _ => "浏览器"
    };

    private void RefreshUi()
    {
        var prevSelectedId = (TransfersListView.SelectedItem as TransferRowVm)?.Task.Id;
        var all = _coordinator.Transfers;
        var activeCount = all.Count(t => t.State is TransferState.Running or TransferState.Queued or TransferState.Verifying);
        var cfapiCount = all.Count(t => t.Origin == TransferOrigin.CloudFilesApi && t.State is TransferState.Running or TransferState.Queued or TransferState.Verifying);
        var winfspCount = all.Count(t => t.Origin == TransferOrigin.WinFspVirtualDisk && t.State is TransferState.Running or TransferState.Queued or TransferState.Verifying);

        SpeedSummaryText.Text = $"活跃任务：{activeCount}（CFAPI：{cfapiCount} · 虚拟磁盘：{winfspCount}）  •  上传：{UiHelpers.FormatSpeed(_coordinator.UploadSpeedBps)}  •  下载：{UiHelpers.FormatSpeed(_coordinator.DownloadSpeedBps)}";

        var statusFilter = (StatusFilterBox.SelectedItem as ComboBoxItem)?.Tag as string ?? "all";
        var originFilter = (OriginFilterBox.SelectedItem as ComboBoxItem)?.Tag as string ?? "all";

        var filtered = all.Where(t =>
        {
            var statusOk = statusFilter switch
            {
                "active" => t.State is TransferState.Queued or TransferState.Running or TransferState.Verifying,
                "completed" => t.State == TransferState.Completed,
                "issues" => t.State is TransferState.Failed or TransferState.Paused or TransferState.Cancelled,
                _ => true
            };
            var originOk = originFilter switch
            {
                "cfapi" => t.Origin == TransferOrigin.CloudFilesApi,
                "winfsp" => t.Origin == TransferOrigin.WinFspVirtualDisk,
                "browser" => t.Origin == TransferOrigin.FileBrowser,
                "sync" => t.Origin is TransferOrigin.FolderSync or TransferOrigin.ShellMenu,
                _ => true
            };
            return statusOk && originOk;
        }).ToList();

        var rows = filtered.Select(t =>
        {
            var kindText = t.Kind switch
            {
                TransferKind.Upload => "上传",
                TransferKind.Download => "下载",
                TransferKind.CrossDriveCopy => "跨盘复制",
                TransferKind.CrossDriveMove => "跨盘迁移",
                _ => "传输"
            };
            var pct = Math.Clamp(t.Progress * 100.0, 0, 100);
            var isCloudCommitting = t.State == TransferState.Verifying;
            var stateText = t.State switch
            {
                TransferState.Queued => "排队中",
                TransferState.Running => $"传输中 · {pct:0}%",
                TransferState.Verifying => "已送达 OpenList，正在上传至目标云盘…",
                TransferState.Paused => "已暂停",
                TransferState.Completed => "已完成 ✓",
                TransferState.Failed => $"失败：{t.ErrorMessage}",
                TransferState.Cancelled => "已取消",
                _ => t.State.ToString()
            };
            var speedAndEta = isCloudCommitting
                ? $"{UiHelpers.FormatBytes(t.TotalBytes)}  •  OpenList 正在加密/写入目标云盘（大文件可能需数分钟，请勿关闭）"
                : $"{UiHelpers.FormatBytes(t.CompletedBytes)} / {UiHelpers.FormatBytes(t.TotalBytes)}  •  {UiHelpers.FormatSpeed(t.BytesPerSecond)}  •  剩余 {UiHelpers.FormatEta(t.EstimatedSecondsRemaining)}";
            var originBadge = !string.IsNullOrWhiteSpace(t.OriginDetail) ? t.OriginDetail! : t.OriginDisplayName;
            return new TransferRowVm(
                t,
                originBadge,
                GetOriginBrush(t.Origin),
                $"[{kindText}] {t.FileName}",
                stateText,
                pct,
                isCloudCommitting,
                $"{t.SourcePath}  →  {t.DestinationPath}",
                speedAndEta);
        }).ToList();

        TransfersListView.ItemsSource = rows;
        EmptyTasksPanel.Visibility = rows.Count == 0 ? Visibility.Visible : Visibility.Collapsed;

        if (prevSelectedId.HasValue)
        {
            var match = rows.FirstOrDefault(r => r.Task.Id == prevSelectedId.Value);
            if (match is not null) TransfersListView.SelectedItem = match;
        }

        // Live cloud activity stream (CFAPI / WinFsp / FileBrowser / Sync mutations)
        var activities = _coordinator.GetRecentCloudActivitiesSnapshot();
        var actRows = activities.Take(80).Select(a => new CloudActivityRowVm(
            GetOriginShort(a.Origin),
            GetOriginBrush(a.Origin),
            a.Action,
            a.Detail,
            a.Timestamp.ToLocalTime().ToString("HH:mm:ss"))).ToList();

        ActivitiesListView.ItemsSource = actRows;
        ActivityCountText.Text = $"{activities.Count} 条记录";
        EmptyActivitiesText.Visibility = actRows.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    private string? ResolveLocalFilePath(TransferTaskRecord task) => task.Kind switch
    {
        TransferKind.Download => task.DestinationPath,
        TransferKind.Upload => task.SourcePath,
        _ => null
    };

    private void TransfersListView_DoubleTapped(object sender, DoubleTappedRoutedEventArgs e)
        => OpenSelectedFile();

    private void TransfersListView_RightTapped(object sender, RightTappedRoutedEventArgs e)
    {
        if ((e.OriginalSource as FrameworkElement)?.DataContext is TransferRowVm row)
            TransfersListView.SelectedItem = row;
    }

    private void OpenSelectedFile_Click(object sender, RoutedEventArgs e) => OpenSelectedFile();

    private void OpenSelectedFile()
    {
        if (TransfersListView.SelectedItem is not TransferRowVm row) return;
        var localPath = ResolveLocalFilePath(row.Task);
        if (string.IsNullOrEmpty(localPath) || !File.Exists(localPath))
        {
            _coordinator.PostError("本地文件尚未下载完成、已为暂存清理文件或已被移动");
            return;
        }
        try
        {
            Process.Start(new ProcessStartInfo(localPath) { UseShellExecute = true });
        }
        catch (Exception ex)
        {
            _coordinator.PostError($"无法打开文件：{ex.Message}");
        }
    }

    private void ShowSelectedInExplorer_Click(object sender, RoutedEventArgs e)
    {
        if (TransfersListView.SelectedItem is not TransferRowVm row) return;
        var localPath = ResolveLocalFilePath(row.Task);
        if (string.IsNullOrEmpty(localPath))
        {
            _coordinator.PostInfo("跨网盘传输任务没有本地文件路径");
            return;
        }
        try
        {
            if (File.Exists(localPath))
            {
                Process.Start(new ProcessStartInfo("explorer.exe", $"/select,\"{localPath}\"") { UseShellExecute = true });
            }
            else
            {
                var dir = Path.GetDirectoryName(localPath);
                if (!string.IsNullOrEmpty(dir) && Directory.Exists(dir))
                    Process.Start(new ProcessStartInfo("explorer.exe", $"\"{dir}\"") { UseShellExecute = true });
                else
                    _coordinator.PostError("目标本地目录不存在");
            }
        }
        catch (Exception ex)
        {
            _coordinator.PostError($"打开资源管理器失败：{ex.Message}");
        }
    }

    private void PauseSelected_Click(object sender, RoutedEventArgs e)
    {
        if (TransfersListView.SelectedItem is TransferRowVm row)
            _ = _coordinator.TransferEngine.PauseTaskAsync(row.Task.Id);
    }

    private void ResumeSelected_Click(object sender, RoutedEventArgs e)
    {
        if (TransfersListView.SelectedItem is TransferRowVm row)
            _ = _coordinator.TransferEngine.ResumeTaskAsync(row.Task.Id);
    }

    private void CancelSelected_Click(object sender, RoutedEventArgs e)
    {
        if (TransfersListView.SelectedItem is TransferRowVm row)
            _ = _coordinator.TransferEngine.CancelTaskAsync(row.Task.Id);
    }

    private void PauseAll_Click(object sender, RoutedEventArgs e) => _ = _coordinator.TransferEngine.PauseAllAsync();
    private void ResumeAll_Click(object sender, RoutedEventArgs e) => _ = _coordinator.TransferEngine.ResumeAllAsync();
    private void RetryAllFailed_Click(object sender, RoutedEventArgs e) => _ = _coordinator.TransferEngine.RetryAllFailedAsync();
    private void ClearCompleted_Click(object sender, RoutedEventArgs e) => _ = _coordinator.TransferEngine.ClearFinishedAsync();
}
