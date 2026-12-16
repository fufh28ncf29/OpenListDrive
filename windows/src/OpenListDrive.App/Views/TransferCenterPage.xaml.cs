using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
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
        var activeCount = _coordinator.Transfers.Count(t => t.State is TransferState.Running or TransferState.Queued or TransferState.Verifying);
        SpeedSummaryText.Text = $"活跃任务：{activeCount}  •  上传：{UiHelpers.FormatSpeed(_coordinator.UploadSpeedBps)}  •  下载：{UiHelpers.FormatSpeed(_coordinator.DownloadSpeedBps)}  •  流式大文件传输 + 断点续传";

        TransfersListView.ItemsSource = _coordinator.Transfers.Select(t =>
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
    }

    private void PauseAll_Click(object sender, RoutedEventArgs e) => _ = _coordinator.TransferEngine.PauseAllAsync();
    private void ResumeAll_Click(object sender, RoutedEventArgs e) => _ = _coordinator.TransferEngine.ResumeAllAsync();
    private void RetryAllFailed_Click(object sender, RoutedEventArgs e) => _ = _coordinator.TransferEngine.RetryAllFailedAsync();
    private void ClearCompleted_Click(object sender, RoutedEventArgs e) => _ = _coordinator.TransferEngine.ClearCompletedAsync();
}
