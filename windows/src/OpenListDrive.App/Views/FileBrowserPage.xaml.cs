using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using OpenListDrive.App.State;
using OpenListDrive.App.Views.Dialogs;
using OpenListDrive.Core.Media;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Paths;
using OpenListDrive.Service;
using Windows.ApplicationModel.DataTransfer;

namespace OpenListDrive.App.Views;

public sealed record FileRowViewModel(
    RemoteFileItem Item,
    string Name,
    string Subtitle,
    string IconGlyph,
    string SizeDisplay,
    string ModifiedDisplay,
    string ProviderDisplay);

public sealed partial class FileBrowserPage : Page
{
    private readonly AppCoordinator _coordinator = App.Coordinator;
    private List<RemoteFileItem> _visibleItems = [];

    public FileBrowserPage()
    {
        InitializeComponent();
        Loaded += (_, _) =>
        {
            _coordinator.StateChanged += OnCoordinatorStateChanged;
            RefreshUi();
        };
        Unloaded += (_, _) => _coordinator.StateChanged -= OnCoordinatorStateChanged;
    }

    private void OnCoordinatorStateChanged() => DispatcherQueue.TryEnqueue(RefreshUi);

    private void RefreshUi()
    {
        CurrentPathText.Text = _coordinator.CurrentPath;
        BackBtn.IsEnabled = _coordinator.BackStack.Count > 0;
        ForwardBtn.IsEnabled = _coordinator.ForwardStack.Count > 0;
        UpBtn.IsEnabled = _coordinator.CurrentPath != "/";
        LoadingRing.IsActive = _coordinator.IsLoadingDirectory;
        ProgressStatusText.Text = _coordinator.DirectoryLoadProgressText ?? _coordinator.LocalIndexProgressText;
        BuildIndexBtn.Content = _coordinator.IsBuildingLocalIndex ? "停止索引" : "本地索引";

        var analysis = _coordinator.AnalyzeCurrentDirectoryMedia(revealHiddenSidecars: ShowSidecarsCheck.IsChecked == true);
        _visibleItems = analysis.VisibleItems.ToList();

        var rows = _visibleItems.Select(item =>
        {
            var hasSidecar = analysis.VideoSidecarsByPath.TryGetValue(item.Path, out var sc);
            var subtitle = hasSidecar && sc is not null
                ? $"已匹配智能封面 ({sc.PosterItem?.Name ?? sc.NfoItem?.Name ?? "媒体元信息"})"
                : (item.IsDir ? "云端文件夹" : OpenListPath.Extension(item.Name).ToUpperInvariant());
            var glyph = item.IsDir ? "\uE8B7"
                : MediaSidecarMatcher.IsImageFile(item.Name) ? "\uE91B"
                : MediaSidecarMatcher.IsVideoFile(item.Name) ? "\uE714"
                : "\uE8A5";
            return new FileRowViewModel(
                item,
                item.Name,
                subtitle,
                glyph,
                item.IsDir ? "—" : UiHelpers.FormatBytes(item.Size),
                item.Modified?.ToLocalTime().ToString("yyyy-MM-dd HH:mm") ?? "—",
                item.Provider ?? _coordinator.CurrentProvider);
        }).ToList();

        FilesListView.ItemsSource = rows;
        EmptyStatePanel.Visibility = !_coordinator.IsLoadingDirectory && rows.Count == 0
            ? Visibility.Visible : Visibility.Collapsed;

        var hiddenNote = analysis.HiddenSidecarPaths.Count > 0
            ? $"  •  已智能隐藏 {analysis.HiddenSidecarPaths.Count} 个 .nfo / -poster / -thumb 附属文件"
            : "";
        StatusMetaText.Text = $"{rows.Count} 项{hiddenNote}";
        FooterIndexText.Text = $"本地目录索引：{_coordinator.LocalIndexDirectoryCount} 目录 / {_coordinator.LocalIndexItemCount} 项  •  提示：直接拖入本地文件或文件夹即可上传，双击图片支持 ← / → 翻页";
    }

    private void Back_Click(object sender, RoutedEventArgs e)
    {
        if (_coordinator.BackStack.Count == 0) return;
        _coordinator.ForwardStack.Push(_coordinator.CurrentPath);
        var prev = _coordinator.BackStack.Pop();
        _ = _coordinator.LoadDirectoryAsync(prev, recordHistory: false, refresh: false);
    }

    private void Forward_Click(object sender, RoutedEventArgs e)
    {
        if (_coordinator.ForwardStack.Count == 0) return;
        _coordinator.BackStack.Push(_coordinator.CurrentPath);
        var next = _coordinator.ForwardStack.Pop();
        _ = _coordinator.LoadDirectoryAsync(next, recordHistory: false, refresh: false);
    }

    private void Up_Click(object sender, RoutedEventArgs e)
        => _ = _coordinator.LoadDirectoryAsync(OpenListPath.Parent(_coordinator.CurrentPath), recordHistory: true, refresh: false);

    private void Refresh_Click(object sender, RoutedEventArgs e)
        => _ = _coordinator.LoadDirectoryAsync(_coordinator.CurrentPath, recordHistory: false, refresh: true);

    private void SearchBox_QuerySubmitted(AutoSuggestBox sender, AutoSuggestBoxQuerySubmittedEventArgs args)
        => _ = _coordinator.SearchAsync(args.QueryText, globalScope: true);

    private void ShowSidecarsCheck_Changed(object sender, RoutedEventArgs e) => RefreshUi();

    private void BuildLocalIndex_Click(object sender, RoutedEventArgs e)
    {
        if (_coordinator.IsBuildingLocalIndex) _coordinator.StopLocalDirectoryIndexing();
        else _coordinator.StartLocalDirectoryIndexing(_coordinator.CurrentPath);
    }

    private async void FilesListView_DoubleTapped(object sender, DoubleTappedRoutedEventArgs e)
    {
        if (FilesListView.SelectedItem is not FileRowViewModel row) return;
        if (row.Item.IsDir)
        {
            await _coordinator.LoadDirectoryAsync(row.Item.Path, recordHistory: true, refresh: false);
            return;
        }
        if (MediaSidecarMatcher.IsImageFile(row.Item.Name) && _coordinator.SelectedSite is { } site && _coordinator.GetClient(site.Id) is { } client)
        {
            var images = _visibleItems.Where(i => !i.IsDir && MediaSidecarMatcher.IsImageFile(i.Name)).ToList();
            var idx = images.FindIndex(i => i.Path == row.Item.Path);
            if (idx >= 0)
            {
                var dlg = new MediaGalleryDialog(client, images, idx) { XamlRoot = XamlRoot };
                await dlg.ShowAsync();
                return;
            }
        }
        // Other files: download to default download folder
        await DownloadItemsAsync([row.Item]);
    }

    private async void UploadFiles_Click(object sender, RoutedEventArgs e)
    {
        if (_coordinator.SelectedSite is not { } site) return;
        var files = await UiHelpers.PickFilesAsync();
        foreach (var file in files)
            await _coordinator.TransferEngine.EnqueueUploadAsync(file, site.Id, OpenListPath.Join(_coordinator.CurrentPath, Path.GetFileName(file)));
        if (files.Count > 0) _coordinator.PostInfo($"已将 {files.Count} 个文件加入上传队列");
    }

    private async void UploadFolder_Click(object sender, RoutedEventArgs e)
    {
        if (_coordinator.SelectedSite is not { } site) return;
        var folder = await UiHelpers.PickFolderAsync();
        if (string.IsNullOrEmpty(folder)) return;
        var count = await _coordinator.TransferEngine.EnqueueFolderUploadAsync(folder, site.Id, _coordinator.CurrentPath, _coordinator.Settings.DefaultIgnorePatterns);
        _coordinator.PostInfo($"已将文件夹内 {count} 个文件加入上传队列");
    }

    private async void NewFolder_Click(object sender, RoutedEventArgs e)
    {
        if (_coordinator.SelectedSite is not { } site || _coordinator.GetClient(site.Id) is not { } client) return;
        var box = new TextBox { PlaceholderText = "输入新文件夹名称" };
        var dlg = new ContentDialog
        {
            Title = "新建云端文件夹",
            Content = box,
            PrimaryButtonText = "创建",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Primary,
            XamlRoot = XamlRoot
        };
        if (await dlg.ShowAsync() == ContentDialogResult.Primary && !string.IsNullOrWhiteSpace(box.Text))
        {
            try
            {
                await client.MakeDirectoryAsync(OpenListPath.Join(_coordinator.CurrentPath, box.Text.Trim()));
                await _coordinator.LoadDirectoryAsync(_coordinator.CurrentPath, recordHistory: false, refresh: true);
            }
            catch (Exception ex) { _coordinator.PostError($"新建文件夹失败：{ex.Message}"); }
        }
    }

    private async void DownloadSelected_Click(object sender, RoutedEventArgs e)
    {
        var items = FilesListView.SelectedItems.OfType<FileRowViewModel>().Select(r => r.Item).ToList();
        await DownloadItemsAsync(items);
    }

    private async Task DownloadItemsAsync(IReadOnlyList<RemoteFileItem> items)
    {
        if (_coordinator.SelectedSite is not { } site || items.Count == 0) return;
        Directory.CreateDirectory(_coordinator.Settings.DefaultDownloadDirectory);
        var count = 0;
        foreach (var item in items.Where(i => !i.IsDir))
        {
            var dest = Path.Combine(_coordinator.Settings.DefaultDownloadDirectory, item.Name);
            await _coordinator.TransferEngine.EnqueueDownloadAsync(site.Id, item.Path, dest, item.Size);
            count++;
        }
        if (count > 0) _coordinator.PostInfo($"已将 {count} 个文件加入下载队列 → {_coordinator.Settings.DefaultDownloadDirectory}");
    }

    private async void ShareSelected_Click(object sender, RoutedEventArgs e)
    {
        if (_coordinator.SelectedSite is not { } site || FilesListView.SelectedItem is not FileRowViewModel row) return;
        var pwdBox = new PasswordBox { PlaceholderText = "可选：设置分享提取密码" };
        var daysBox = new NumberBox { Header = "有效期（小时，0 为永久）", Minimum = 0, Maximum = 8760, Value = 24 };
        var maxDlBox = new NumberBox { Header = "最大下载次数（0 为不限）", Minimum = 0, Maximum = 10000, Value = 0 };
        var directCheck = new CheckBox { Content = "优先使用网盘直链（无密码/过期限制时）" };

        var panel = new StackPanel { Spacing = 10 };
        panel.Children.Add(new TextBlock { Text = $"分享对象：{row.Item.Path}", TextWrapping = TextWrapping.Wrap });
        panel.Children.Add(pwdBox);
        panel.Children.Add(daysBox);
        panel.Children.Add(maxDlBox);
        panel.Children.Add(directCheck);

        var dlg = new ContentDialog
        {
            Title = "创建文件分享链接",
            Content = panel,
            PrimaryButtonText = "生成链接与二维码",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Primary,
            XamlRoot = XamlRoot
        };
        if (await dlg.ShowAsync() != ContentDialogResult.Primary) return;

        try
        {
            var expires = daysBox.Value > 0 ? TimeSpan.FromHours(daysBox.Value) : (TimeSpan?)null;
            var result = await _coordinator.ShareService.CreateShareAsync(
                new ShareCreationRequest(site, row.Item, pwdBox.Password, expires, (int)maxDlBox.Value, true, directCheck.IsChecked == true),
                _coordinator.Settings);
            await _coordinator.RefreshSnapshotsAsync();
            UiHelpers.CopyToClipboard(result.Record.ShareUrl);

            var msg = $"链接已复制：{result.Record.ShareUrl}\n范围：{result.Record.ScopeDisplayName}";
            if (!string.IsNullOrEmpty(result.ReachabilityWarning))
                msg += $"\n⚠️ {result.ReachabilityWarning}";
            _coordinator.PostInfo(msg);
        }
        catch (Exception ex) { _coordinator.PostError($"创建分享失败：{ex.Message}"); }
    }

    private async void RenameSelected_Click(object sender, RoutedEventArgs e)
    {
        if (_coordinator.SelectedSite is not { } site || _coordinator.GetClient(site.Id) is not { } client) return;
        if (FilesListView.SelectedItem is not FileRowViewModel row) return;
        var box = new TextBox { Text = row.Item.Name };
        var dlg = new ContentDialog
        {
            Title = "重命名",
            Content = box,
            PrimaryButtonText = "确定",
            CloseButtonText = "取消",
            XamlRoot = XamlRoot
        };
        if (await dlg.ShowAsync() == ContentDialogResult.Primary && !string.IsNullOrWhiteSpace(box.Text))
        {
            try
            {
                await client.RenameAsync(row.Item.Path, box.Text.Trim());
                await _coordinator.LoadDirectoryAsync(_coordinator.CurrentPath, recordHistory: false, refresh: true);
            }
            catch (Exception ex) { _coordinator.PostError($"重命名失败：{ex.Message}"); }
        }
    }

    private async void DeleteSelected_Click(object sender, RoutedEventArgs e)
    {
        if (_coordinator.SelectedSite is not { } site || _coordinator.GetClient(site.Id) is not { } client) return;
        var items = FilesListView.SelectedItems.OfType<FileRowViewModel>().Select(r => r.Item).ToList();
        if (items.Count == 0) return;

        var dlg = new ContentDialog
        {
            Title = "确认删除云端文件",
            Content = $"确定要删除选中的 {items.Count} 个云端项目吗？此操作无法撤销。",
            PrimaryButtonText = "删除",
            CloseButtonText = "取消",
            XamlRoot = XamlRoot
        };
        if (await dlg.ShowAsync() == ContentDialogResult.Primary)
        {
            try
            {
                await client.RemoveAsync(_coordinator.CurrentPath, items.Select(i => i.Name));
                await _coordinator.LoadDirectoryAsync(_coordinator.CurrentPath, recordHistory: false, refresh: true);
            }
            catch (Exception ex) { _coordinator.PostError($"删除失败：{ex.Message}"); }
        }
    }

    private void Page_DragOver(object sender, DragEventArgs e)
    {
        if (e.DataView.Contains(StandardDataFormats.StorageItems))
            e.AcceptedOperation = DataPackageOperation.Copy;
    }

    private async void Page_Drop(object sender, DragEventArgs e)
    {
        if (_coordinator.SelectedSite is not { } site || !e.DataView.Contains(StandardDataFormats.StorageItems)) return;
        var storageItems = await e.DataView.GetStorageItemsAsync();
        var count = 0;
        foreach (var si in storageItems)
        {
            if (Directory.Exists(si.Path))
                count += await _coordinator.TransferEngine.EnqueueFolderUploadAsync(si.Path, site.Id, _coordinator.CurrentPath, _coordinator.Settings.DefaultIgnorePatterns);
            else if (File.Exists(si.Path))
            {
                await _coordinator.TransferEngine.EnqueueUploadAsync(si.Path, site.Id, OpenListPath.Join(_coordinator.CurrentPath, Path.GetFileName(si.Path)));
                count++;
            }
        }
        if (count > 0) _coordinator.PostInfo($"已通过拖拽加入 {count} 个上传任务");
    }
}
