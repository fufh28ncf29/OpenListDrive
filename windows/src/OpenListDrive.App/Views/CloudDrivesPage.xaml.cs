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
        _coordinator.VirtualDriveManager.RefreshWinFspDetection();
        WinFspStatusText.Text = _coordinator.VirtualDriveManager.IsWinFspAvailable
            ? $"已检测到官方已签名 WinFsp 驱动 ({_coordinator.VirtualDriveManager.WinFspVersion ?? "已安装"}) — 支持在「此电脑」挂载真实独立盘符、随机读取与视频拖动"
            : "尚未检测到官方已签名 WinFsp 驱动 — 请先点击右侧「一键安装官方 WinFsp (winget)」安装后即可挂载独立虚拟盘符";
        InstallWinFspBtn.Visibility = _coordinator.VirtualDriveManager.IsWinFspAvailable ? Visibility.Collapsed : Visibility.Visible;

        var prevCloudId = (CloudRootsList.SelectedItem as CloudRootRowVm)?.Config.Id;
        var cloudRows = _coordinator.CloudSyncRoots.Select(r =>
        {
            var connected = _coordinator.CloudFilesProvider.IsConnected(r.Id);
            return new CloudRootRowVm(
                r,
                r.DisplayName,
                $"本地：{r.LocalRootPath}  ⇄  云端：{r.RemoteRootPath}",
                connected ? "已连接（CFAPI 运行中）" : "未连接");
        }).ToList();
        CloudRootsList.ItemsSource = cloudRows;
        if (cloudRows.Count > 0)
            CloudRootsList.SelectedItem = cloudRows.FirstOrDefault(r => r.Config.Id == prevCloudId) ?? cloudRows[0];

        var prevMountId = (VirtualDrivesList.SelectedItem as VirtualDriveRowVm)?.Config.Id;
        var mountRows = _coordinator.VirtualDriveMounts.Select(m =>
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
        VirtualDrivesList.ItemsSource = mountRows;
        if (mountRows.Count > 0)
            VirtualDrivesList.SelectedItem = mountRows.FirstOrDefault(r => r.Config.Id == prevMountId) ?? mountRows[0];

        WarmIndexBtn.Content = _coordinator.IsBuildingLocalIndex ? "停止本地索引" : "建立本地完整索引（极速提速虚拟盘）";
        IndexWarmStatusText.Text = _coordinator.IsBuildingLocalIndex
            ? _coordinator.LocalIndexProgressText
            : $"当前本地 SQLite 完整索引：{_coordinator.LocalIndexDirectoryCount} 个目录 / {_coordinator.LocalIndexItemCount} 个文件（WinFsp 虚拟磁盘优先直接读取内存+本地索引，零网络迟滞）";
    }

    private async void AddCloudSyncRoot_Click(object sender, RoutedEventArgs e)
    {
        if (_coordinator.SelectedSite is not { } site)
        {
            _coordinator.PostError("请先连接一个 OpenList 站点");
            return;
        }
        var drives = await _coordinator.GetConfiguredCloudDrivesAsync(site.Id);
        var defaultPath = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "OpenList Drive");
        var nameBox = new TextBox { Header = "显示名称", Text = $"OpenList Drive ({site.Name})" };
        var localBox = new TextBox { Header = "本地云盘根目录路径", Text = defaultPath };
        var driveCombo = new ComboBox
        {
            Header = "选择要挂载的云盘路径",
            ItemsSource = drives.Select(d => d.DisplayName).ToList(),
            SelectedIndex = 0,
            HorizontalAlignment = HorizontalAlignment.Stretch
        };

        var pickBtn = new Button { Content = "浏览本地目录…" };
        pickBtn.Click += async (_, _) =>
        {
            var picked = await UiHelpers.PickFolderAsync();
            if (!string.IsNullOrEmpty(picked)) localBox.Text = picked;
        };

        var panel = new StackPanel { Spacing = 10, Width = 440 };
        panel.Children.Add(nameBox);
        panel.Children.Add(localBox);
        panel.Children.Add(pickBtn);
        panel.Children.Add(driveCombo);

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

        var remotePath = (driveCombo.SelectedIndex >= 0 && driveCombo.SelectedIndex < drives.Count)
            ? drives[driveCombo.SelectedIndex].MountPath : "/";
        var cfg = new CloudSyncRootConfig
        {
            SiteId = site.Id,
            DisplayName = string.IsNullOrWhiteSpace(nameBox.Text) ? "OpenList Drive" : nameBox.Text.Trim(),
            LocalRootPath = localBox.Text.Trim(),
            RemoteRootPath = remotePath,
            Enabled = true,
            AutoConnectOnLaunch = true
        };
        await _coordinator.AddAndConnectCloudSyncRootAsync(cfg);
    }

    private void OpenSelectedCloudRoot_Click(object sender, RoutedEventArgs e)
    {
        var row = CloudRootsList.SelectedItem as CloudRootRowVm
            ?? (CloudRootsList.ItemsSource as IEnumerable<CloudRootRowVm>)?.FirstOrDefault();
        if (row is null)
        {
            _coordinator.PostError("请先添加一个云盘同步根目录");
            return;
        }
        if (Directory.Exists(row.Config.LocalRootPath))
            AppCoordinator.OpenPathInExplorer(row.Config.LocalRootPath);
        else
            _coordinator.PostError($"云盘根目录不存在：{row.Config.LocalRootPath}");
    }

    private async void RemoveSelectedCloudRoot_Click(object sender, RoutedEventArgs e)
    {
        var row = CloudRootsList.SelectedItem as CloudRootRowVm
            ?? (CloudRootsList.ItemsSource as IEnumerable<CloudRootRowVm>)?.FirstOrDefault();
        if (row is not null)
            await _coordinator.RemoveCloudSyncRootAsync(row.Config);
    }

    private async void AddVirtualDrive_Click(object sender, RoutedEventArgs e)
    {
        if (_coordinator.SelectedSite is not { } site)
        {
            _coordinator.PostError("请先连接一个 OpenList 站点");
            return;
        }
        var drives = await _coordinator.GetConfiguredCloudDrivesAsync(site.Id);
        var letters = VirtualDriveManager.GetAvailableDriveLetters();
        var letterCombo = new ComboBox
        {
            Header = "选择盘符",
            ItemsSource = letters.Select(c => $"{c}:").ToList(),
            SelectedIndex = 0,
            HorizontalAlignment = HorizontalAlignment.Stretch
        };
        var labelBox = new TextBox { Header = "卷标名称", Text = $"OpenList ({site.Name})" };
        var driveCombo = new ComboBox
        {
            Header = "选择已配置的云盘路径",
            ItemsSource = drives.Select(d => d.DisplayName).ToList(),
            SelectedIndex = drives.Count > 1 ? 1 : 0,
            HorizontalAlignment = HorizontalAlignment.Stretch
        };
        var readOnlyCheck = new CheckBox { Content = "只读挂载（保护云端重要资料）" };
        var autoMountCheck = new CheckBox { Content = "登录后自动挂载", IsChecked = true };

        var panel = new StackPanel { Spacing = 10, Width = 440 };
        panel.Children.Add(letterCombo);
        panel.Children.Add(labelBox);
        panel.Children.Add(driveCombo);
        panel.Children.Add(readOnlyCheck);
        panel.Children.Add(autoMountCheck);

        var dlg = new ContentDialog
        {
            Title = "挂载独立虚拟磁盘 (WinFsp)",
            Content = panel,
            PrimaryButtonText = "立即挂载",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Primary,
            XamlRoot = XamlRoot
        };
        if (await dlg.ShowAsync() != ContentDialogResult.Primary) return;

        var chosenLetter = (letterCombo.SelectedItem as string)?[0] ?? 'O';
        var chosenRemote = (driveCombo.SelectedIndex >= 0 && driveCombo.SelectedIndex < drives.Count)
            ? drives[driveCombo.SelectedIndex].MountPath : "/";
        var cfg = new VirtualDriveMountConfig
        {
            SiteId = site.Id,
            DriveLetter = chosenLetter,
            VolumeLabel = string.IsNullOrWhiteSpace(labelBox.Text) ? "OpenList Drive" : labelBox.Text.Trim(),
            RemoteRootPath = chosenRemote,
            ReadOnly = readOnlyCheck.IsChecked == true,
            AutoMountOnLaunch = autoMountCheck.IsChecked == true
        };
        await _coordinator.MountVirtualDriveAsync(cfg);
    }

    private void OpenSelectedVirtualDrive_Click(object sender, RoutedEventArgs e)
    {
        var row = VirtualDrivesList.SelectedItem as VirtualDriveRowVm
            ?? (VirtualDrivesList.ItemsSource as IEnumerable<VirtualDriveRowVm>)?.FirstOrDefault();
        if (row is null)
        {
            _coordinator.PostError("请先创建一个虚拟磁盘挂载");
            return;
        }
        var rootPath = $"{row.Config.DriveLetter}:\\";
        if (!_coordinator.VirtualDriveManager.IsMounted(row.Config.Id) || !Directory.Exists(rootPath))
        {
            _coordinator.PostError($"虚拟磁盘 {rootPath} 尚未成功挂载（请先确认已安装官方 WinFsp 并点击「挂载所选」）。");
            return;
        }
        AppCoordinator.OpenPathInExplorer(rootPath);
    }

    private async void MountSelectedVirtualDrive_Click(object sender, RoutedEventArgs e)
    {
        var row = VirtualDrivesList.SelectedItem as VirtualDriveRowVm
            ?? (VirtualDrivesList.ItemsSource as IEnumerable<VirtualDriveRowVm>)?.FirstOrDefault();
        if (row is not null)
            await _coordinator.MountVirtualDriveAsync(row.Config);
    }

    private async void UnmountSelectedVirtualDrive_Click(object sender, RoutedEventArgs e)
    {
        var row = VirtualDrivesList.SelectedItem as VirtualDriveRowVm
            ?? (VirtualDrivesList.ItemsSource as IEnumerable<VirtualDriveRowVm>)?.FirstOrDefault();
        if (row is not null)
            await _coordinator.UnmountVirtualDriveAsync(row.Config.Id);
    }

    private void BuildFullIndexForVirtualDrive_Click(object sender, RoutedEventArgs e)
    {
        if (_coordinator.IsBuildingLocalIndex)
        {
            _coordinator.StopLocalDirectoryIndexing();
            return;
        }
        var row = VirtualDrivesList.SelectedItem as VirtualDriveRowVm
            ?? (VirtualDrivesList.ItemsSource as IEnumerable<VirtualDriveRowVm>)?.FirstOrDefault();
        _coordinator.StartLocalDirectoryIndexing(row?.Config.RemoteRootPath ?? "/");
    }

    private void RefreshWinFsp_Click(object sender, RoutedEventArgs e)
    {
        _coordinator.VirtualDriveManager.RefreshWinFspDetection();
        RefreshUi();
        _coordinator.PostInfo(_coordinator.VirtualDriveManager.IsWinFspAvailable
            ? $"已检测到 WinFsp 驱动 ({_coordinator.VirtualDriveManager.WinFspVersion ?? "可用"})"
            : "尚未检测到 WinFsp 驱动，安装完成后请再次点击刷新");
    }

    private void InstallWinFsp_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            Process.Start(new ProcessStartInfo("cmd.exe", "/c winget install --id WinFsp.WinFsp -e --accept-source-agreements --accept-package-agreements & pause")
            {
                UseShellExecute = true
            });
            _coordinator.PostInfo("已启动官方 WinFsp 安装窗口，安装完成后点击「刷新驱动状态」即可挂载虚拟磁盘");
        }
        catch
        {
            try { Process.Start(new ProcessStartInfo("https://winfsp.dev/rel/") { UseShellExecute = true }); } catch { }
        }
    }
}
