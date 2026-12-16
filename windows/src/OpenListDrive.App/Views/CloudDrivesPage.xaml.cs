using System.Diagnostics;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using OpenListDrive.App.State;
using OpenListDrive.Core.Models;
using OpenListDrive.VirtualDisk;

namespace OpenListDrive.App.Views;

public sealed record CloudRootRowVm(CloudSyncRootConfig Config, string Title, string Detail, string Status);
public sealed record VirtualDriveRowVm(VirtualDriveMountConfig Config, string Title, string Detail, string Status);

public sealed partial class CloudDrivesPage : Page
{
    private readonly AppCoordinator _coordinator = App.Coordinator;

    public CloudDrivesPage()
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
        WinFspStatusText.Text = _coordinator.VirtualDriveManager.IsWinFspAvailable
            ? $"已检测到官方已签名 WinFsp 驱动 ({_coordinator.VirtualDriveManager.WinFspVersion}) — 支持高性能随机读取、视频进度拖动与只读/缓存挂载"
            : "尚未安装官方 WinFsp 驱动（当前可使用系统 WebDAV 兼容盘符映射；推荐安装官方签名 WinFsp 获得最佳体验）";
        InstallWinFspBtn.Visibility = _coordinator.VirtualDriveManager.IsWinFspAvailable ? Visibility.Collapsed : Visibility.Visible;

        CloudRootsList.ItemsSource = _coordinator.CloudSyncRoots.Select(r =>
        {
            var connected = _coordinator.CloudFilesProvider.IsConnected(r.Id);
            return new CloudRootRowVm(
                r,
                r.DisplayName,
                $"本地：{r.LocalRootPath}  ⇄  云端：{r.RemoteRootPath}",
                connected ? "已连接（CFAPI 运行中）" : "未连接");
        }).ToList();

        VirtualDrivesList.ItemsSource = _coordinator.VirtualDriveMounts.Select(m =>
        {
            var mounted = _coordinator.VirtualDriveManager.IsMounted(m.Id);
            var active = _coordinator.VirtualDriveManager.ActiveMounts.FirstOrDefault(a => a.Config.Id == m.Id);
            var mode = m.ReadOnly ? "只读" : "读写缓存";
            return new VirtualDriveRowVm(
                m,
                $"{m.DriveLetter}:\\  ({m.VolumeLabel})",
                $"云端目录：{m.RemoteRootPath}  •  模式：{mode}  •  缓存上限：{m.MaxCacheMegabytes} MB",
                mounted ? (active?.StatusMessage ?? "已挂载") : "未挂载");
        }).ToList();
    }

    private async void AddCloudSyncRoot_Click(object sender, RoutedEventArgs e)
    {
        if (_coordinator.SelectedSite is not { } site)
        {
            _coordinator.PostError("请先连接一个 OpenList 站点");
            return;
        }
        var defaultPath = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "OpenList Drive");
        var nameBox = new TextBox { Header = "显示名称", Text = $"OpenList Drive ({site.Name})" };
        var localBox = new TextBox { Header = "本地云盘根目录路径", Text = defaultPath };
        var remoteBox = new TextBox { Header = "云端挂载路径", Text = "/" };

        var pickBtn = new Button { Content = "浏览本地目录…" };
        pickBtn.Click += async (_, _) =>
        {
            var picked = await UiHelpers.PickFolderAsync();
            if (!string.IsNullOrEmpty(picked)) localBox.Text = picked;
        };

        var panel = new StackPanel { Spacing = 10 };
        panel.Children.Add(nameBox);
        panel.Children.Add(localBox);
        panel.Children.Add(pickBtn);
        panel.Children.Add(remoteBox);

        var dlg = new ContentDialog
        {
            Title = "添加资源管理器云盘同步根目录 (CFAPI)",
            Content = panel,
            PrimaryButtonText = "注册并连接",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Primary,
            XamlRoot = XamlRoot
        };
        if (await dlg.ShowAsync() != ContentDialogResult.Primary) return;

        var cfg = new CloudSyncRootConfig
        {
            SiteId = site.Id,
            DisplayName = string.IsNullOrWhiteSpace(nameBox.Text) ? "OpenList Drive" : nameBox.Text.Trim(),
            LocalRootPath = localBox.Text.Trim(),
            RemoteRootPath = string.IsNullOrWhiteSpace(remoteBox.Text) ? "/" : remoteBox.Text.Trim(),
            Enabled = true,
            AutoConnectOnLaunch = true
        };
        await _coordinator.AddAndConnectCloudSyncRootAsync(cfg);
    }

    private void OpenSelectedCloudRoot_Click(object sender, RoutedEventArgs e)
    {
        if (CloudRootsList.SelectedItem is CloudRootRowVm row)
            AppCoordinator.OpenPathInExplorer(row.Config.LocalRootPath);
    }

    private async void RemoveSelectedCloudRoot_Click(object sender, RoutedEventArgs e)
    {
        if (CloudRootsList.SelectedItem is CloudRootRowVm row)
            await _coordinator.RemoveCloudSyncRootAsync(row.Config);
    }

    private async void AddVirtualDrive_Click(object sender, RoutedEventArgs e)
    {
        if (_coordinator.SelectedSite is not { } site)
        {
            _coordinator.PostError("请先连接一个 OpenList 站点");
            return;
        }
        var letters = VirtualDriveManager.GetAvailableDriveLetters();
        var letterCombo = new ComboBox
        {
            Header = "选择盘符",
            ItemsSource = letters.Select(c => $"{c}:").ToList(),
            SelectedIndex = 0
        };
        var labelBox = new TextBox { Header = "卷标名称", Text = $"OpenList ({site.Name})" };
        var remoteBox = new TextBox { Header = "云端挂载路径", Text = "/" };
        var readOnlyCheck = new CheckBox { Content = "只读挂载（保护云端重要资料）" };
        var autoMountCheck = new CheckBox { Content = "登录后自动挂载", IsChecked = true };

        var panel = new StackPanel { Spacing = 10 };
        panel.Children.Add(letterCombo);
        panel.Children.Add(labelBox);
        panel.Children.Add(remoteBox);
        panel.Children.Add(readOnlyCheck);
        panel.Children.Add(autoMountCheck);

        var dlg = new ContentDialog
        {
            Title = "挂载独立虚拟磁盘",
            Content = panel,
            PrimaryButtonText = "立即挂载",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Primary,
            XamlRoot = XamlRoot
        };
        if (await dlg.ShowAsync() != ContentDialogResult.Primary) return;

        var chosenLetter = (letterCombo.SelectedItem as string)?[0] ?? 'O';
        var cfg = new VirtualDriveMountConfig
        {
            SiteId = site.Id,
            DriveLetter = chosenLetter,
            VolumeLabel = string.IsNullOrWhiteSpace(labelBox.Text) ? "OpenList Drive" : labelBox.Text.Trim(),
            RemoteRootPath = string.IsNullOrWhiteSpace(remoteBox.Text) ? "/" : remoteBox.Text.Trim(),
            ReadOnly = readOnlyCheck.IsChecked == true,
            AutoMountOnLaunch = autoMountCheck.IsChecked == true
        };
        await _coordinator.MountVirtualDriveAsync(cfg);
    }

    private void OpenSelectedVirtualDrive_Click(object sender, RoutedEventArgs e)
    {
        if (VirtualDrivesList.SelectedItem is VirtualDriveRowVm row)
            AppCoordinator.OpenPathInExplorer($"{row.Config.DriveLetter}:\\");
    }

    private async void MountSelectedVirtualDrive_Click(object sender, RoutedEventArgs e)
    {
        if (VirtualDrivesList.SelectedItem is VirtualDriveRowVm row)
            await _coordinator.MountVirtualDriveAsync(row.Config);
    }

    private async void UnmountSelectedVirtualDrive_Click(object sender, RoutedEventArgs e)
    {
        if (VirtualDrivesList.SelectedItem is VirtualDriveRowVm row)
            await _coordinator.UnmountVirtualDriveAsync(row.Config.Id);
    }

    private void InstallWinFsp_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            Process.Start(new ProcessStartInfo("https://winfsp.dev/rel/") { UseShellExecute = true });
        }
        catch { }
    }
}
