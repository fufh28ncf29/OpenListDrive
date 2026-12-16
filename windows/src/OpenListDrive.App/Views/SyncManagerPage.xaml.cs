using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using OpenListDrive.App.State;
using OpenListDrive.Core.Models;

namespace OpenListDrive.App.Views;

public sealed record SyncTaskRowVm(FolderSyncTask Task, string Title, string Mapping, string LastStatus, string DirectionBadge);
public sealed record ConflictRowVm(SyncConflictRecord Record, string OriginalPath, string Detail);

public sealed partial class SyncManagerPage : Page
{
    private readonly AppCoordinator _coordinator = App.Coordinator;

    public SyncManagerPage()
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
        SyncStatusSummaryText.Text = $"引擎状态：{_coordinator.SyncStatusDisplay}  •  共 {_coordinator.FolderSyncTasks.Count} 个任务  •  {_coordinator.Conflicts.Count} 项未处理冲突";
        PauseResumeBtn.Content = _coordinator.SyncStatus == SyncEngineStatus.PausedByUser ? "恢复同步" : "暂停同步";

        TasksListView.ItemsSource = _coordinator.FolderSyncTasks.Select(t =>
        {
            var running = _coordinator.RunningSyncTaskIds.Contains(t.Id);
            var dirLabel = t.Direction switch
            {
                SyncDirection.Bidirectional => "双向同步",
                SyncDirection.UploadOnly => "单向上传",
                SyncDirection.AutoBackup => "自动备份",
                SyncDirection.DownloadOnly => "单向下载",
                _ => "同步"
            };
            return new SyncTaskRowVm(
                t,
                running ? $"{t.Name}（同步中…）" : t.Name,
                $"{t.LocalFolderPath}  ⇄  {t.RemoteFolderPath}",
                $"{t.LastStatus}" + (t.LastSyncAt.HasValue ? $"  •  上次：{t.LastSyncAt.Value.ToLocalTime():HH:mm:ss}" : ""),
                dirLabel);
        }).ToList();

        ConflictsListView.ItemsSource = _coordinator.Conflicts.Select(c =>
            new ConflictRowVm(c, c.OriginalPath, $"冲突副本：{c.ConflictCopyPath}  •  原因：{c.Reason}")).ToList();
    }

    private void PauseResume_Click(object sender, RoutedEventArgs e) => _coordinator.TogglePauseSync();

    private void SyncAllNow_Click(object sender, RoutedEventArgs e) => _ = _coordinator.TriggerManualSyncAllAsync(showEmptyHint: true);

    private async void AddSyncTask_Click(object sender, RoutedEventArgs e)
    {
        if (_coordinator.SelectedSite is not { } site)
        {
            _coordinator.PostError("请先连接一个 OpenList 站点");
            return;
        }
        var nameBox = new TextBox { Header = "任务名称", Text = "文稿同步" };
        var localBox = new TextBox
        {
            Header = "本地文件夹路径",
            Text = Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments)
        };
        var pickBtn = new Button { Content = "选择本地文件夹…" };
        pickBtn.Click += async (_, _) =>
        {
            var picked = await UiHelpers.PickFolderAsync();
            if (!string.IsNullOrEmpty(picked)) localBox.Text = picked;
        };
        var remoteBox = new TextBox { Header = "云端目标路径", Text = "/Documents" };
        var dirCombo = new ComboBox
        {
            Header = "同步方向",
            ItemsSource = new[] { "双向同步", "单向上传", "自动备份（只增不删）", "单向下载" },
            SelectedIndex = 0
        };

        var panel = new StackPanel { Spacing = 10 };
        panel.Children.Add(nameBox);
        panel.Children.Add(localBox);
        panel.Children.Add(pickBtn);
        panel.Children.Add(remoteBox);
        panel.Children.Add(dirCombo);

        var dlg = new ContentDialog
        {
            Title = "新建本地目录同步任务",
            Content = panel,
            PrimaryButtonText = "创建并立即同步",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Primary,
            XamlRoot = XamlRoot
        };
        if (await dlg.ShowAsync() != ContentDialogResult.Primary) return;

        var dir = dirCombo.SelectedIndex switch
        {
            1 => SyncDirection.UploadOnly,
            2 => SyncDirection.AutoBackup,
            3 => SyncDirection.DownloadOnly,
            _ => SyncDirection.Bidirectional
        };
        var task = new FolderSyncTask
        {
            SiteId = site.Id,
            Name = string.IsNullOrWhiteSpace(nameBox.Text) ? "目录同步" : nameBox.Text.Trim(),
            LocalFolderPath = localBox.Text.Trim(),
            RemoteFolderPath = string.IsNullOrWhiteSpace(remoteBox.Text) ? "/" : remoteBox.Text.Trim(),
            Direction = dir,
            IgnorePatterns = _coordinator.Settings.DefaultIgnorePatterns.ToList()
        };
        await _coordinator.AddFolderSyncTaskAsync(task);
    }

    private void SyncSelected_Click(object sender, RoutedEventArgs e)
    {
        if (TasksListView.SelectedItem is SyncTaskRowVm row)
            _ = _coordinator.RunFolderSyncNowAsync(row.Task);
    }

    private void OpenLocalFolder_Click(object sender, RoutedEventArgs e)
    {
        if (TasksListView.SelectedItem is SyncTaskRowVm row)
            AppCoordinator.OpenPathInExplorer(row.Task.LocalFolderPath);
    }

    private async void DeleteSelectedTask_Click(object sender, RoutedEventArgs e)
    {
        if (TasksListView.SelectedItem is SyncTaskRowVm row)
        {
            await _coordinator.SyncEngine.RemoveFolderSyncTaskAsync(row.Task.Id);
            await _coordinator.RefreshSnapshotsAsync();
            _coordinator.PostInfo($"已移除同步任务「{row.Task.Name}」（本地与云端文件均已保留）");
        }
    }

    private async void ResolveConflict_Click(object sender, RoutedEventArgs e)
    {
        if (ConflictsListView.SelectedItem is ConflictRowVm row)
        {
            await _coordinator.Database.MarkConflictResolvedAsync(row.Record.Id);
            await _coordinator.RefreshSnapshotsAsync();
        }
    }
}
