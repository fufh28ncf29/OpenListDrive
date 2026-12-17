using System.Diagnostics;
using System.Text;
using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using OpenListDrive.App.State;

namespace OpenListDrive.App.Views;

internal sealed record CinemaItem(string Id, string Title, string Info, string Detail, string Poster, string Group,
    bool Personal, bool Favorite, string Time, int Progress);
internal sealed record CinemaRoot(string Id, string Title, int Count, Guid Site, string Path, bool Personal, bool Sync);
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
        Category.ItemsSource = new[] { "全部","个人视频","电影","剧集","继续观看","历史","收藏","多版本","缺集","未匹配" };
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
            kind = Kind.SelectedIndex == 0 ? "personal" : "film",
            sync = Kind.SelectedIndex == 0 && SyncMissing.IsChecked == true,
            token = Kind.SelectedIndex == 0 ? "" : Token.Password.Trim(), path = Folder.Text, query = Query.Text,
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
        Kind.IsEnabled = SyncMissing.IsEnabled = Toolbar.IsHitTestVisible = Wall.IsEnabled = Paging.IsHitTestVisible = SettingsPanel.IsHitTestVisible = Category.IsEnabled = Query.IsEnabled = Folder.IsEnabled = Token.IsEnabled = false;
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
            Kind.IsEnabled = SyncMissing.IsEnabled = Toolbar.IsHitTestVisible = Wall.IsEnabled = Paging.IsHitTestVisible = SettingsPanel.IsHitTestVisible = Category.IsEnabled = Query.IsEnabled = Folder.IsEnabled = Token.IsEnabled = true;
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
            var type = root.Personal ? (root.Sync ? "个人 · 写回" : "个人 · 本地") : "影视";
            var label = new TextBlock { Text = type + "     " + root.Title, VerticalAlignment = VerticalAlignment.Center, TextTrimming = TextTrimming.CharacterEllipsis };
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
            if (_app.SelectedSite?.Id == root.Site)
            {
                var edit = new Button { Content = "设置" };
                edit.Click += (_,_) => {
                    Folder.Text = root.Path;
                    Kind.SelectedIndex = root.Personal ? 0 : 1;
                    SyncMissing.IsChecked = root.Sync;
                    Notice.Text = "修改此目录的设置后，点「保存并扫描」生效。";
                };
                buttons.Children.Add(edit);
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
        Summary.Text = $"{r.Total} 项   ·   {r.Roots?.Length ?? 0} 个目录";
        PageNumber.Text = $"第 {_offset / 60 + 1} 页，共 {Math.Max(1,(r.Total + 59) / 60)} 页";
        Paging.Visibility = r.Total > 60 || _offset > 0 ? Visibility.Visible : Visibility.Collapsed;
        Prev.IsEnabled = _offset > 0;
        Next.IsEnabled = _offset + 60 < r.Total;
        EmptyLabel.Visibility = r.Items is { Length: > 0 } ? Visibility.Collapsed : Visibility.Visible;
        _items = r.Items ?? [];
        LayoutWall(Wall.ActualWidth, true);
    }

    private CinemaItem[] _items = [];
    private int _tileWidth;

    private void Kind_Changed(object sender, SelectionChangedEventArgs e)
    {
        if (PersonalOptions == null || FilmOptions == null) return;
        PersonalOptions.Visibility = Kind.SelectedIndex == 0 ? Visibility.Visible : Visibility.Collapsed;
        FilmOptions.Visibility = Kind.SelectedIndex == 1 ? Visibility.Visible : Visibility.Collapsed;
    }

    private void Wall_SizeChanged(object sender, SizeChangedEventArgs e) => LayoutWall(e.NewSize.Width, false);

    private void LayoutWall(double available, bool force)
    {
        if (available < 60) return;
        bool landscape = _items.Any(f => f.Personal);
        int columns = Math.Max(1,(int)((available - 18) / (landscape ? 242 : 172)));
        int width = (int)((available - 18) / columns) - 16;
        if (!force && width == _tileWidth) return;
        _tileWidth = width;
        Wall.Items.Clear();
        foreach (var film in _items) Wall.Items.Add(Tile(film, width, landscape));
    }

    private static SolidColorBrush Tint(byte a, byte r, byte g, byte b) =>
        new(Windows.UI.Color.FromArgb(a,r,g,b));

    private FrameworkElement Tile(CinemaItem film, int width, bool landscape)
    {
        var height = Math.Round(width * (landscape ? 9.0/16 : 1.46));
        var stack = new StackPanel { Width = width, Spacing = 5, Margin = new Thickness(7,7,7,15) };
        var panel = new Grid { Height = height, CornerRadius = new CornerRadius(12), Background = Tint(255,29,42,59) };
        if (File.Exists(film.Poster))
        {
            var image = new BitmapImage { DecodePixelWidth = width * 2, UriSource = new Uri(film.Poster) };
            panel.Children.Add(new Image { Source = image, Stretch = landscape && !film.Personal ? Stretch.Uniform : Stretch.UniformToFill });
        }
        else panel.Children.Add(new FontIcon { Glyph = "\uE714", FontSize = 36, Foreground = Tint(150,202,224,248) });

        var overlay = new Grid { VerticalAlignment = VerticalAlignment.Bottom, Height = 64, IsHitTestVisible = false };
        var gradient = new LinearGradientBrush { StartPoint = new Windows.Foundation.Point(0,0), EndPoint = new Windows.Foundation.Point(0,1) };
        gradient.GradientStops.Add(new GradientStop { Offset = 0, Color = Windows.UI.Color.FromArgb(0,0,0,0) });
        gradient.GradientStops.Add(new GradientStop { Offset = 1, Color = Windows.UI.Color.FromArgb(173,0,0,0) });
        overlay.Background = gradient;
        overlay.Children.Add(new TextBlock { Text = film.Time, FontSize = 12, Margin = new Thickness(12),
            Foreground = Tint(255,255,255,255), HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Bottom });
        panel.Children.Add(overlay);
        if (film.Progress > 0) panel.Children.Add(new Border { Height = 4, Width = width * film.Progress/100.0,
            Background = Tint(255,69,221,192), HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Bottom });

        var open = new Button { Padding = new Thickness(0), BorderThickness = new Thickness(0),
            Background = Tint(0,0,0,0), HorizontalAlignment = HorizontalAlignment.Stretch, VerticalAlignment = VerticalAlignment.Stretch };
        ToolTipService.SetToolTip(open,film.Title + (film.Group.Length > 0 ? " · 查看分集或来源" : " · 查看详情"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(open,film.Title);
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
            var play = new Button { Width = 34, Height = 34, CornerRadius = new CornerRadius(17),
                Content = new FontIcon { Glyph = "\uE768", FontSize = 15, Foreground = Tint(255,19,29,42) },
                Padding = new Thickness(0), Background = Tint(245,246,252,255), Margin = new Thickness(10),
                HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Bottom };
            ToolTipService.SetToolTip(play,film.Progress is > 0 and < 100 ? "继续播放" : "播放");
            play.Click += async (_,_) => await RequestAsync("play",film.Id);
            panel.Children.Add(play);
            var check = new CheckBox { HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Top,
                MinWidth = 28, Width = 28, Margin = new Thickness(6), IsChecked = _selected.Contains(film.Id) };
            ToolTipService.SetToolTip(check,"选择以批量整理");
            check.Click += (_,_) => {
                if (check.IsChecked == true) _selected.Add(film.Id);
                else _selected.Remove(film.Id);
                UpdateSelection();
            };
            panel.Children.Add(check);
        }
        stack.Children.Add(panel);
        var title = new TextBlock { Text = (film.Favorite ? "♥  " : "") + film.Title, FontSize = 15,
            FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, TextTrimming = TextTrimming.CharacterEllipsis, Margin = new Thickness(2,3,2,0) };
        ToolTipService.SetToolTip(title,film.Title);
        stack.Children.Add(title);
        stack.Children.Add(new TextBlock { Text = film.Info, FontSize = 12, Opacity = 0.7, Margin = new Thickness(2,0,2,0),
            TextTrimming = TextTrimming.CharacterEllipsis });
        return stack;
    }

    private async Task DetailAsync(CinemaItem item)
    {
        var area = new StackPanel { Spacing = 14 };
        if (File.Exists(item.Poster))
        {
            area.Children.Add(new Border { CornerRadius = new CornerRadius(12), Background = Tint(255,16,23,32),
                Child = new Image { Source = new BitmapImage(new Uri(item.Poster)), Height = 215, Stretch = Stretch.Uniform } });
        }
        area.Children.Add(new TextBlock { Text = item.Detail, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true });
        var correction = new TextBox { PlaceholderText = "输入片名或 TMDB ID" };
        var dialog = new ContentDialog { XamlRoot = XamlRoot, Title = item.Title, Content = new ScrollViewer { Content = area, MaxHeight = 430 },
            PrimaryButtonText = item.Progress is > 0 and < 100 ? "继续播放" : "播放", DefaultButton = ContentDialogButton.Primary,
            SecondaryButtonText = item.Favorite ? "取消收藏" : "收藏", CloseButtonText = "关闭" };
        bool editing = false;
        if (!item.Personal)
        {
            area.Children.Add(correction);
            var fix = new Button { Content = "锁定匹配" };
            area.Children.Add(fix);
            fix.Click += (_,_) => { editing = true; dialog.Hide(); };
        }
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
