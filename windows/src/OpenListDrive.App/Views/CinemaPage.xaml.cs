using System.Diagnostics;
using System.Text;
using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using OpenListDrive.App.State;

namespace OpenListDrive.App.Views;

internal sealed record CinemaItem(string Id, string Title, string Info, string Detail, string Poster, string Group);
internal sealed record CinemaRoot(string Id, string Title, int Count);
internal sealed record CinemaResult(CinemaItem[]? Items, CinemaRoot[]? Roots, int Total,
    string? Message, string? Next, string? Plan, string? Error);

public sealed partial class CinemaPage : Page
{
    private readonly AppCoordinator _app = App.Coordinator;
    private readonly HashSet<string> _selected = new();
    private bool _busy, _pause;
    private int _offset;
    private string _group = "";
    private static readonly JsonSerializerOptions JsonOptions = new(JsonSerializerDefaults.Web);

    public CinemaPage()
    {
        InitializeComponent();
        Category.ItemsSource = new[] { "全部","电影","剧集","继续观看","历史","收藏","多版本","缺集","未匹配" };
        Category.SelectedIndex = 0;
        Loaded += async (_, _) =>
        {
            Folder.Text = _app.CinemaPath ?? _app.CurrentPath;
            if (_app.CinemaPath != null) Manage.IsChecked = true;
            _app.CinemaPath = null;
            await RequestAsync("list");
        };
        Unloaded += (_, _) => _pause = true;
    }

    private async Task<CinemaResult> SendAsync(string op, string id, string value, string confirm)
    {
        var sites = _app.Sites.Where(s => s.Enabled && !s.IsWebDav && _app.GetClient(s.Id) != null)
            .Select(s => new {
                id = s.Id, name = s.Name, url = _app.GetClient(s.Id)!.BaseUri.AbsoluteUri,
                token = _app.GetClient(s.Id)!.CurrentToken ?? "", user = s.Username,
                root = s.RootPath, @protected = s.ReadOnlyStoragePaths
            }).ToArray();
        var input = JsonSerializer.Serialize(new {
            op, id, value, confirm, sites, site = _app.SelectedSite?.Id, db = _app.Container.RootDirectory,
            token = Token.Password.Trim(), path = Folder.Text, query = Query.Text,
            filter = Category.SelectedItem as string, group = _group, offset = _offset, ids = _selected.Order().ToArray()
        });
        var dir = Path.Combine(AppContext.BaseDirectory,"Cinema");
        var options = new ProcessStartInfo(Path.Combine(dir,"node.exe"))
        {
            UseShellExecute = false, WorkingDirectory = dir, CreateNoWindow = true,
            RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true,
            StandardInputEncoding = new UTF8Encoding(false), StandardOutputEncoding = Encoding.UTF8
        };
        options.Environment.Remove("NODE_OPTIONS");
        options.Environment.Remove("NODE_PATH");
        options.ArgumentList.Add("--no-warnings");
        options.ArgumentList.Add(Path.Combine(dir,"main.mjs"));
        using var p = Process.Start(options) ?? throw new IOException("媒体引擎启动失败");
        var output = p.StandardOutput.ReadToEndAsync();
        var errors = p.StandardError.ReadToEndAsync();
        await p.StandardInput.WriteAsync(input);
        p.StandardInput.Close();
        await p.WaitForExitAsync();
        await errors;
        if (p.ExitCode != 0) throw new IOException("媒体引擎异常退出，请检查安装包");
        return JsonSerializer.Deserialize<CinemaResult>(await output,JsonOptions) ?? throw new IOException("未收到媒体库数据");
    }

    private async Task RequestAsync(string op, string id = "", string value = "")
    {
        if (_busy) return;
        _busy = true;
        _pause = false;
        var scanning = op is "add" or "scan" or "rescan";
        PauseBtn.Visibility = scanning ? Visibility.Visible : Visibility.Collapsed;
        PauseBtn.Content = "暂停扫描";
        Toolbar.IsHitTestVisible = Wall.IsEnabled = Paging.IsHitTestVisible = SettingsPanel.IsHitTestVisible = Category.IsEnabled = Query.IsEnabled = Folder.IsEnabled = Token.IsEnabled = false;
        Working.IsActive = true;
        Notice.Text = scanning ? "扫描中，已完成的目录会自动保存…" : op == "play" ? "正在使用 mpv 播放。按 J 切换字幕，按 # 切换音轨。" : "";
        try
        {
            while (true)
            {
                var r = await SendAsync(op,id,value,"");
                if (!string.IsNullOrEmpty(r.Plan))
                {
                    if (!await ConfirmAsync("确认写入网盘", "遇到冲突会停止，已完成的操作不会自动撤销。\n\n" + r.Plan)) break;
                    r = await SendAsync(op,id,value,r.Plan);
                }
                if (!string.IsNullOrEmpty(r.Error))
                {
                    if (scanning) { Manage.IsChecked = true; Render(await SendAsync("list","","","")); }
                    Notice.Text = r.Error;
                    break;
                }
                Render(r);
                if (string.IsNullOrEmpty(r.Next)) break;
                if (_pause) { Notice.Text = "已暂停，在管理媒体库中继续扫描"; break; }
                op = "scan";
                id = r.Next;
            }
        }
        catch (Exception e) { Notice.Text = "媒体中心操作失败：" + e.Message; }
        finally
        {
            _busy = Working.IsActive = false;
            PauseBtn.Visibility = Visibility.Collapsed;
            Toolbar.IsHitTestVisible = Wall.IsEnabled = Paging.IsHitTestVisible = SettingsPanel.IsHitTestVisible = Category.IsEnabled = Query.IsEnabled = Folder.IsEnabled = Token.IsEnabled = true;
        }
    }

    private void Render(CinemaResult r)
    {
        _selected.Clear();
        UpdateSelection();
        Wall.Items.Clear();
        Folders.Children.Clear();
        if (r.Roots is not { Length: > 0 }) Manage.IsChecked = true;
        SettingsPanel.Visibility = Manage.IsChecked == true ? Visibility.Visible : Visibility.Collapsed;
        foreach (var root in r.Roots ?? [])
        {
            var line = new Grid { ColumnSpacing = 6 };
            line.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1,GridUnitType.Star) });
            line.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            var label = new TextBlock { Text = root.Title, VerticalAlignment = VerticalAlignment.Center, TextTrimming = TextTrimming.CharacterEllipsis };
            ToolTipService.SetToolTip(label,root.Title);
            line.Children.Add(label);
            var buttons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
            Grid.SetColumn(buttons,1);
            if (root.Count > 0)
            {
                var resume = new Button { Content = $"继续扫描 ({root.Count})" };
                resume.Click += async (_,_) => await RequestAsync("scan",root.Id);
                buttons.Children.Add(resume);
            }
            var scan = new Button { Content = "重新扫描" };
            scan.Click += async (_,_) => await RequestAsync("rescan",root.Id);
            var remove = new Button { Content = "移除" };
            remove.Click += async (_,_) => {
                if (await ConfirmAsync("移除媒体库？",root.Title + "\n移除本地索引及观看记录，保留网盘文件。"))
                {
                    ResetView();
                    await RequestAsync("remove",root.Id);
                }
            };
            buttons.Children.Add(scan);
            buttons.Children.Add(remove);
            line.Children.Add(buttons);
            Folders.Children.Add(line);
        }
        Category.Visibility = _group.Length == 0 ? Visibility.Visible : Visibility.Collapsed;
        ReturnBtn.Visibility = _group.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        Query.Visibility = Category.Visibility;
        Notice.Text = r.Message ?? "";
        Summary.Text = $"共 {r.Total} 项    ·    第 {_offset / 60 + 1} 页";
        Prev.IsEnabled = _offset > 0;
        Next.IsEnabled = _offset + 60 < r.Total;
        EmptyLabel.Visibility = r.Items is { Length: > 0 } ? Visibility.Collapsed : Visibility.Visible;
        foreach (var film in r.Items ?? []) Wall.Items.Add(Tile(film));
    }

    private FrameworkElement Tile(CinemaItem film)
    {
        var stack = new StackPanel { Width = 156, Spacing = 5, Margin = new Thickness(6) };
        var panel = new Grid { Height = 228, CornerRadius = new CornerRadius(10),
            Background = new SolidColorBrush(Windows.UI.Color.FromArgb(45,100,110,197)) };
        var content = new Grid { Width = 156, Height = 228 };
        content.Children.Add(new TextBlock { Text = film.Title, FontSize = 17, Margin = new Thickness(14),
            TextWrapping = TextWrapping.Wrap, TextAlignment = TextAlignment.Center, VerticalAlignment = VerticalAlignment.Center });
        if (File.Exists(film.Poster))
        {
            var image = new BitmapImage { DecodePixelWidth = 312, UriSource = new Uri(film.Poster) };
            content.Children.Add(new Image { Source = image, Stretch = Stretch.UniformToFill });
        }
        var open = new Button { Content = content, Padding = new Thickness(0), BorderThickness = new Thickness(0) };
        open.Click += async (_,_) => {
            if (film.Group.Length > 0)
            {
                _group = film.Group;
                _offset = 0;
                await RequestAsync("list");
            }
            else await DetailAsync(film);
        };
        panel.Children.Add(open);
        if (film.Group.Length == 0)
        {
            var check = new CheckBox { HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Top,
                MinWidth = 28, Width = 28, Margin = new Thickness(6) };
            ToolTipService.SetToolTip(check,"选择此版本进行批量整理");
            check.Click += (_,_) => {
                if (check.IsChecked == true) _selected.Add(film.Id);
                else _selected.Remove(film.Id);
                UpdateSelection();
            };
            panel.Children.Add(check);
        }
        stack.Children.Add(panel);
        stack.Children.Add(new TextBlock { Text = film.Title, TextTrimming = TextTrimming.CharacterEllipsis });
        stack.Children.Add(new TextBlock { Text = film.Info, FontSize = 12, Opacity = 0.72, MaxLines = 2, TextWrapping = TextWrapping.Wrap });
        return stack;
    }

    private async Task DetailAsync(CinemaItem item)
    {
        var area = new StackPanel { Spacing = 12 };
        area.Children.Add(new TextBlock { Text = item.Detail, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true });
        var correction = new TextBox { PlaceholderText = "输入片名或 TMDB ID 后锁定匹配" };
        area.Children.Add(correction);
        var fix = new Button { Content = "锁定匹配" };
        area.Children.Add(fix);
        var dialog = new ContentDialog { XamlRoot = XamlRoot, Title = item.Title, Content = new ScrollViewer { Content = area, MaxHeight = 420 },
            PrimaryButtonText = "播放 / 续播", SecondaryButtonText = "切换收藏", CloseButtonText = "关闭" };
        bool editing = false;
        fix.Click += (_,_) => { editing = true; dialog.Hide(); };
        var action = await dialog.ShowAsync();
        if (editing) { ResetView(); await RequestAsync("match",item.Id,correction.Text); }
        else if (action == ContentDialogResult.Primary) await RequestAsync("play",item.Id);
        else if (action == ContentDialogResult.Secondary) await RequestAsync("fav",item.Id);
    }

    private async Task<bool> ConfirmAsync(string title,string description)
    {
        var d = new ContentDialog { XamlRoot = XamlRoot, Title = title, PrimaryButtonText = "确认执行", CloseButtonText = "取消",
            Content = new ScrollViewer { MaxHeight = 360, Content = new TextBlock {
                Text = description, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true } } };
        return await d.ShowAsync() == ContentDialogResult.Primary;
    }
    private void UpdateSelection() { Organize.Content = $"整理 ({_selected.Count})"; Organize.IsEnabled = _selected.Count != 0; }
    private void ResetView() { _offset = 0; _group = ""; }
    private void Pause_Click(object sender, RoutedEventArgs e) { _pause = true; PauseBtn.Content = "正在暂停"; }
    private void Manage_Click(object sender, RoutedEventArgs e) => SettingsPanel.Visibility = Manage.IsChecked == true ? Visibility.Visible : Visibility.Collapsed;
    private async void Category_Changed(object sender, SelectionChangedEventArgs e) { if (IsLoaded) { ResetView(); await RequestAsync("list"); } }
    private async void Query_Submitted(AutoSuggestBox sender, AutoSuggestBoxQuerySubmittedEventArgs args) { ResetView(); await RequestAsync("list"); }
    private async void Back_Click(object sender, RoutedEventArgs e) { ResetView(); await RequestAsync("list"); }
    private async void Refresh_Click(object sender, RoutedEventArgs e) => await RequestAsync("list");
    private async void Add_Click(object sender, RoutedEventArgs e) { ResetView(); await RequestAsync("add"); }
    private async void Prev_Click(object sender, RoutedEventArgs e) { _offset -= 60; await RequestAsync("list"); }
    private async void Next_Click(object sender, RoutedEventArgs e) { _offset += 60; await RequestAsync("list"); }
    private async void Organize_Click(object sender, RoutedEventArgs e) => await RequestAsync("organize",value:(string)((MenuFlyoutItem)sender).Tag);
}
