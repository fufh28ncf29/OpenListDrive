using System.Diagnostics;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using OpenListDrive.App.State;
using OpenListDrive.Core.Models;

namespace OpenListDrive.App.Views;

public sealed record TransferRowVm(
    TransferTaskRecord Task,
    string Title,
    string StatusBadge,
    double Percent,
    string RouteInfo,
    string SpeedAndEta);

public sealed partial class TransferCenterPage : Page
{
    private readonly AppCoordinator _coordinator = App.Coordinator;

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

    private void RefreshUi()
    {
        var prevSelectedId = (TransfersListView.SelectedItem as TransferRowVm)?.Task.Id;
        var activeCount = _coordinator.Transfers.Count(t => t.State is TransferState.Running or TransferState.Queued or TransferState.Verifying);
        SpeedSummaryText.Text = $"活跃任务：{activeCount}  •  上传：{UiHelpers.FormatSpeed(_coordinator.UploadSpeedBps)}  •  下载：{UiHelpers.FormatSpeed(_coordinator.DownloadSpeedBps)}  •  默认下载目录：{_coordinator.Settings.DefaultDownloadDirectory}";

        var rows = _coordinator.Transfers.Select(t =>
        {
            var kindText = t.Kind switch
            {
                TransferKind.Upload => "上传",
                TransferKind.Download => "下载",
                TransferKind.CrossDriveCopy => "跨盘复制",
                TransferKind.CrossDriveMove => "跨盘迁移",
                _ => "传输"
            };
            var stateText = t.State switch
            {
                TransferState.Queued => "排队中",
                TransferState.Running => "传输中",
                TransferState.Verifying => "校验中",
                TransferState.Paused => "已暂停",
                TransferState.Completed => "已完成",
                TransferState.Failed => $"失败：{t.ErrorMessage}",
                TransferState.Cancelled => "已取消",
                _ => t.State.ToString()
            };
            return new TransferRowVm(
                t,
                $"[{kindText}] {t.FileName}",
                stateText,
                t.Progress * 100.0,
                $"{t.SourcePath}  →  {t.DestinationPath}",
                $"{UiHelpers.FormatBytes(t.CompletedBytes)} / {UiHelpers.FormatBytes(t.TotalBytes)}  •  {UiHelpers.FormatSpeed(t.BytesPerSecond)}  •  剩余 {UiHelpers.FormatEta(t.EstimatedSecondsRemaining)}");
        }).ToList();

        TransfersListView.ItemsSource = rows;
        if (prevSelectedId.HasValue)
        {
            var match = rows.FirstOrDefault(r => r.Task.Id == prevSelectedId.Value);
            if (match is not null) TransfersListView.SelectedItem = match;
        }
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
            _coordinator.PostError("本地文件尚未下载完成或已被移动");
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
                    _coordinator.PostError("目标下载目录不存在");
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
