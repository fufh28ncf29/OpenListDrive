using System.Diagnostics;
using System.Text;
using System.Text.Json;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using OpenListDrive.App.State;
using OpenListDrive.Core.Paths;

namespace OpenListDrive.App.Views;

internal sealed record CinemaItem(
    string Id,
    string Title,
    string Info,
    string Detail,
    string Poster,
    string Group,
    bool Personal,
    bool Favorite,
    string Time,
    int Progress,
    string? Badge = null,
    string? Codec = null,
    string? Audio = null,
    string? Fps = null,
    string? Resolution = null,
    string? Date = null,
    string? Recorded = null,
    string? Plot = null,
    string? Site = null,
    string? SiteId = null,
    string? Path = null,
    string? Size = null,
    long Played = 0);

internal sealed record CinemaRoot(string Id, string Title, int Count, Guid Site, string Path, bool Personal, bool Sync);

internal sealed record CinemaResult(
    CinemaItem[]? Items,
    CinemaRoot[]? Roots,
    int Total,
    string? Message,
    string? Next,
    string? Plan,
    string? Error);

public sealed partial class CinemaPage : Page
{
    private static readonly string[] Categories =
        ["全部", "个人视频", "继续观看", "收藏", "电影", "剧集", "历史", "多版本", "缺集", "未匹配"];

    private static readonly JsonSerializerOptions JsonOptions = new(JsonSerializerDefaults.Web);

    private readonly AppCoordinator _app = App.Coordinator;
    private readonly HashSet<string> _selected = new();
    private readonly Dictionary<string, Button> _filterButtons = new();

    private CinemaItem[] _items = [];
    private CinemaItem? _heroItem;
    private CinemaItem? _detailItem;
    private bool _busy, _pause;
    private int _offset;
    private int _lastColumns;
    private int _lastTileWidth;
    private string _group = "";
    private string _activeFilter = "全部";
    private string _aspectMode = "auto";

    public CinemaPage()
    {
        InitializeComponent();
        BuildFilterPills();
        UpdateAspectButtons();
        Loaded += async (_, _) =>
        {
            Folder.Text = _app.CinemaPath ?? _app.CurrentPath;
            if (_app.CinemaPath != null) Manage.IsChecked = true;
            _app.CinemaPath = null;
            await RequestAsync("list");
        };
        Unloaded += (_, _) => _pause = true;
    }

    private void BuildFilterPills()
    {
        FilterPills.Children.Clear();
        _filterButtons.Clear();
        foreach (var cat in Categories)
        {
            var btn = new Button
            {
                Content = cat,
                Tag = cat,
                CornerRadius = new CornerRadius(16),
                Padding = new Thickness(14, 6, 14, 6),
                BorderThickness = new Thickness(1),
                FontSize = 13
            };
            btn.Click += async (_, _) =>
            {
                if (_busy || _activeFilter == cat) return;
                _activeFilter = cat;
                UpdateFilterPillStyles();
                ResetView();
                await RequestAsync("list");
            };
            _filterButtons[cat] = btn;
            FilterPills.Children.Add(btn);
        }
        UpdateFilterPillStyles();
    }

    private void UpdateFilterPillStyles()
    {
        foreach (var (cat, btn) in _filterButtons)
        {
            var active = cat == _activeFilter;
            btn.Background = active ? Tint(255, 45, 212, 191) : Tint(22, 255, 255, 255);
            btn.BorderBrush = active ? Tint(255, 45, 212, 191) : Tint(34, 255, 255, 255);
            btn.Foreground = active ? Tint(255, 6, 20, 24) : Tint(255, 215, 227, 240);
            btn.FontWeight = active ? FontWeights.Bold : FontWeights.Normal;
        }
    }

    private void UpdateAspectButtons()
    {
        StyleAspectBtn(AspectAutoBtn, _aspectMode == "auto");
        StyleAspectBtn(AspectWideBtn, _aspectMode == "wide");
        StyleAspectBtn(AspectPosterBtn, _aspectMode == "poster");
    }

    private static void StyleAspectBtn(Button btn, bool active)
    {
        btn.Background = active ? Tint(44, 45, 212, 191) : Tint(0, 0, 0, 0);
        btn.Foreground = active ? Tint(255, 94, 234, 212) : Tint(255, 160, 178, 198);
        btn.FontWeight = active ? FontWeights.SemiBold : FontWeights.Normal;
    }

    private void Aspect_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: string mode }) return;
        _aspectMode = mode;
        UpdateAspectButtons();
        LayoutWall(MainScroll.ActualWidth, force: true);
    }

    private async Task<CinemaResult> SendAsync(string op, string id, string value, string confirm)
    {
        var sites = _app.Sites.Where(s => s.Enabled && !s.IsWebDav && _app.GetClient(s.Id) != null)
            .Select(s => new
            {
                id = s.Id,
                name = s.Name,
                url = _app.GetClient(s.Id)!.BaseUri.AbsoluteUri,
                token = _app.GetClient(s.Id)!.CurrentToken ?? "",
                user = s.Username,
                root = s.RootPath,
                @protected = s.ReadOnlyStoragePaths
            }).ToArray();

        var input = JsonSerializer.Serialize(new
        {
            op,
            id,
            value,
            confirm,
            sites,
            site = _app.SelectedSite?.Id,
            db = _app.Container.RootDirectory,
            kind = Kind.SelectedIndex == 0 ? "personal" : "film",
            sync = Kind.SelectedIndex == 0 && SyncMissing.IsChecked == true,
            token = Kind.SelectedIndex == 0 ? "" : Token.Password.Trim(),
            path = Folder.Text,
            query = Query.Text,
            filter = _activeFilter,
            group = _group,
            offset = _offset,
            ids = _selected.Order().ToArray()
        });

        var dir = Path.Combine(AppContext.BaseDirectory, "Cinema");
        var options = new ProcessStartInfo(Path.Combine(dir, "node.exe"))
        {
            UseShellExecute = false,
            WorkingDirectory = dir,
            CreateNoWindow = true,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            StandardInputEncoding = new UTF8Encoding(false),
            StandardOutputEncoding = Encoding.UTF8
        };
        options.Environment.Remove("NODE_OPTIONS");
        options.Environment.Remove("NODE_PATH");
        options.ArgumentList.Add("--no-warnings");
        options.ArgumentList.Add(Path.Combine(dir, "main.mjs"));

        using var p = Process.Start(options) ?? throw new IOException("媒体引擎启动失败");
        var output = p.StandardOutput.ReadToEndAsync();
        var errors = p.StandardError.ReadToEndAsync();
        await p.StandardInput.WriteAsync(input);
        p.StandardInput.Close();
        await p.WaitForExitAsync();
        await errors;
        if (p.ExitCode != 0) throw new IOException("媒体引擎异常退出，请检查安装包");
        return JsonSerializer.Deserialize<CinemaResult>(await output, JsonOptions) ?? throw new IOException("未收到媒体库数据");
    }

    private async Task RequestAsync(string op, string id = "", string value = "")
    {
        if (_busy) return;
        _busy = true;
        _pause = false;
        var scanning = op is "add" or "scan" or "rescan";
        PauseBtn.Visibility = scanning ? Visibility.Visible : Visibility.Collapsed;
        PauseBtn.Content = "暂停扫描";
        SetUiInteractive(false);
        Working.IsActive = true;
        SetNotice(scanning
            ? "正在扫描目录并检测同名 NFO / 封面，缺失项将按设置自动生成…"
            : op == "play"
                ? "正在使用内置 mpv 影院播放器播放（悬停进度条可预览缩略图 · 空格暂停 · J 切字幕 · # 切音轨）。"
                : "");
        try
        {
            while (true)
            {
                var r = await SendAsync(op, id, value, "");
                if (!string.IsNullOrEmpty(r.Plan))
                {
                    if (!await ConfirmAsync("确认写入网盘", "遇到冲突会停止，已完成的操作不会自动撤销。\n\n" + r.Plan)) break;
                    r = await SendAsync(op, id, value, r.Plan);
                }
                if (!string.IsNullOrEmpty(r.Error))
                {
                    if (scanning) { Manage.IsChecked = true; Render(await SendAsync("list", "", "", "")); }
                    SetNotice(r.Error);
                    break;
                }
                Render(r);
                if (string.IsNullOrEmpty(r.Next)) break;
                if (_pause) { SetNotice("已暂停，可在「管理媒体库」中继续扫描"); break; }
                op = "scan";
                id = r.Next;
            }
        }
        catch (Exception e) { SetNotice("媒体中心操作失败：" + e.Message); }
        finally
        {
            _busy = Working.IsActive = false;
            PauseBtn.Visibility = Visibility.Collapsed;
            SetUiInteractive(true);
        }
    }

    private void SetUiInteractive(bool enabled)
    {
        Kind.IsEnabled = SyncMissing.IsEnabled = Folder.IsEnabled = Token.IsEnabled = Query.IsEnabled = enabled;
        Toolbar.IsHitTestVisible = FilterRow.IsHitTestVisible = MainScroll.IsHitTestVisible = SettingsPanel.IsHitTestVisible = enabled;
    }

    private void SetNotice(string? message)
    {
        var text = message?.Trim() ?? "";
        Notice.Text = text;
        NoticeBanner.Visibility = text.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    private void Render(CinemaResult r)
    {
        _selected.Clear();
        UpdateSelection();
        Folders.Children.Clear();

        if (r.Roots is not { Length: > 0 }) Manage.IsChecked = true;
        SettingsPanel.Visibility = Manage.IsChecked == true ? Visibility.Visible : Visibility.Collapsed;

        foreach (var root in r.Roots ?? [])
        {
            var card = new Border
            {
                Background = Tint(255, 16, 25, 39),
                BorderBrush = Tint(28, 255, 255, 255),
                BorderThickness = new Thickness(1),
                CornerRadius = new CornerRadius(10),
                Padding = new Thickness(12, 8, 12, 8)
            };
            var line = new Grid { ColumnSpacing = 10 };
            line.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            line.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            line.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

            var modeText = root.Personal ? (root.Sync ? "个人 · 自动写回" : "个人 · 仅本地") : "电影与剧集";
            var modeBg = root.Personal
                ? (root.Sync ? Tint(34, 45, 212, 191) : Tint(34, 96, 165, 250))
                : Tint(34, 245, 158, 11);
            var modeFg = root.Personal
                ? (root.Sync ? Tint(255, 94, 234, 212) : Tint(255, 147, 197, 253))
                : Tint(255, 252, 211, 77);

            var badge = new Border
            {
                Background = modeBg,
                CornerRadius = new CornerRadius(8),
                Padding = new Thickness(8, 3, 8, 3),
                VerticalAlignment = VerticalAlignment.Center,
                Child = new TextBlock { Text = modeText, FontSize = 11, FontWeight = FontWeights.SemiBold, Foreground = modeFg }
            };
            line.Children.Add(badge);

            var label = new TextBlock
            {
                Text = root.Title,
                VerticalAlignment = VerticalAlignment.Center,
                TextTrimming = TextTrimming.CharacterEllipsis,
                Foreground = Tint(255, 232, 240, 250),
                FontSize = 13
            };
            Grid.SetColumn(label, 1);
            ToolTipService.SetToolTip(label, root.Title);
            line.Children.Add(label);

            var buttons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
            Grid.SetColumn(buttons, 2);
            if (root.Count > 0)
            {
                var resume = new Button { Content = $"继续扫描 ({root.Count})", CornerRadius = new CornerRadius(8) };
                resume.Click += async (_, _) => await RequestAsync("scan", root.Id);
                buttons.Children.Add(resume);
            }
            if (_app.SelectedSite?.Id == root.Site)
            {
                var edit = new Button { Content = "设置", CornerRadius = new CornerRadius(8) };
                edit.Click += (_, _) =>
                {
                    Folder.Text = root.Path;
                    Kind.SelectedIndex = root.Personal ? 0 : 1;
                    SyncMissing.IsChecked = root.Sync;
                    SetNotice("已载入该目录配置，修改后点击「保存并扫描」生效。");
                };
                buttons.Children.Add(edit);
            }
            var scan = new Button { Content = "重扫", CornerRadius = new CornerRadius(8) };
            scan.Click += async (_, _) => await RequestAsync("rescan", root.Id);
            var remove = new Button { Content = "移除", CornerRadius = new CornerRadius(8) };
            remove.Click += async (_, _) =>
            {
                if (await ConfirmAsync("移除媒体库？", root.Title + "\n仅移除本机索引及观看记录，保留网盘中的视频与附属文件。"))
                {
                    ResetView();
                    await RequestAsync("remove", root.Id);
                }
            };
            buttons.Children.Add(scan);
            buttons.Children.Add(remove);
            line.Children.Add(buttons);
            card.Child = line;
            Folders.Children.Add(card);
        }

        FilterRow.Visibility = _group.Length == 0 ? Visibility.Visible : Visibility.Collapsed;
        ReturnBtn.Visibility = _group.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        Query.Visibility = _group.Length == 0 ? Visibility.Visible : Visibility.Collapsed;

        SetNotice(r.Message);
        Summary.Text = $"{r.Total} 项 · {r.Roots?.Length ?? 0} 个媒体库";
        PageNumber.Text = $"第 {_offset / 60 + 1} 页，共 {Math.Max(1, (r.Total + 59) / 60)} 页";
        Paging.Visibility = r.Total > 60 || _offset > 0 ? Visibility.Visible : Visibility.Collapsed;
        Prev.IsEnabled = _offset > 0;
        Next.IsEnabled = _offset + 60 < r.Total;

        _items = r.Items ?? [];
        var hasItems = _items.Length > 0;
        EmptyLabel.Visibility = hasItems ? Visibility.Collapsed : Visibility.Visible;
        MainScroll.Visibility = hasItems ? Visibility.Visible : Visibility.Collapsed;

        if (_detailItem is not null)
        {
            var refreshed = _items.FirstOrDefault(x => x.Id == _detailItem.Id);
            if (refreshed is not null) ShowDetail(refreshed);
        }

        RenderHero();
        RenderContinueShelf();
        SectionHeading.Text = _group.Length > 0 ? "分集与多版本" : _activeFilter == "全部" ? "全部视频" : _activeFilter;
        SectionSubCount.Text = $"({r.Total})";
        LayoutWall(MainScroll.ActualWidth, force: true);
    }

    private void RenderHero()
    {
        var showHero = _items.Length > 0
            && _group.Length == 0
            && _offset == 0
            && string.IsNullOrWhiteSpace(Query.Text)
            && _activeFilter is "全部" or "个人视频" or "电影" or "剧集";

        if (!showHero)
        {
            _heroItem = null;
            HeroCard.Visibility = Visibility.Collapsed;
            return;
        }

        var featured = _items.FirstOrDefault(i => i.Progress is > 0 and < 100 && File.Exists(i.Poster))
            ?? _items.FirstOrDefault(i => File.Exists(i.Poster))
            ?? _items[0];
        _heroItem = featured;
        HeroCard.Visibility = Visibility.Visible;

        HeroBackdrop.Source = File.Exists(featured.Poster)
            ? new BitmapImage { DecodePixelWidth = 1280, UriSource = new Uri(featured.Poster) }
            : null;

        HeroBadges.Children.Clear();
        HeroBadges.Children.Add(MakePill(
            featured.Progress is > 0 and < 100 ? "继续观看" : featured.Personal ? "个人影像" : "精选收录",
            Tint(48, 45, 212, 191), Tint(255, 94, 234, 212)));
        if (!string.IsNullOrWhiteSpace(featured.Badge))
            HeroBadges.Children.Add(MakePill(featured.Badge, Tint(36, 255, 255, 255), Tint(255, 241, 245, 249)));
        if (!string.IsNullOrWhiteSpace(featured.Codec))
            HeroBadges.Children.Add(MakePill(featured.Codec, Tint(28, 255, 255, 255), Tint(255, 203, 213, 225)));
        if (!string.IsNullOrWhiteSpace(featured.Site))
            HeroBadges.Children.Add(MakePill(featured.Site, Tint(28, 255, 255, 255), Tint(255, 186, 204, 224)));

        HeroTitle.Text = featured.Title;
        HeroMeta.Text = string.Join("  ·  ", new[] { featured.Date, featured.Time, featured.Resolution, featured.Size }
            .Where(s => !string.IsNullOrWhiteSpace(s)));
        var plotText = !string.IsNullOrWhiteSpace(featured.Plot) ? featured.Plot : featured.Path ?? featured.Info;
        HeroPlot.Text = plotText;
        HeroPlot.Visibility = string.IsNullOrWhiteSpace(plotText) ? Visibility.Collapsed : Visibility.Visible;

        HeroPlayLabel.Text = featured.Group.Length > 0
            ? "浏览分集 / 版本"
            : featured.Progress is > 0 and < 100 ? "继续播放" : "立即播放";
        HeroFavIcon.Glyph = featured.Favorite ? "\uEB52" : "\uEB51";
        HeroFavIcon.Foreground = featured.Favorite ? Tint(255, 251, 113, 133) : Tint(255, 255, 255, 255);

        if (featured.Progress is > 0 and < 100)
        {
            HeroProgressTrack.Visibility = Visibility.Visible;
            HeroProgressFill.Width = Math.Max(40, 620 * featured.Progress / 100.0);
        }
        else
        {
            HeroProgressTrack.Visibility = Visibility.Collapsed;
        }
    }

    private void RenderContinueShelf()
    {
        ContinueRow.Children.Clear();
        var showShelf = _group.Length == 0 && _offset == 0 && string.IsNullOrWhiteSpace(Query.Text) && _activeFilter == "全部";
        var inProgress = showShelf
            ? _items.Where(i => i.Group.Length == 0 && i.Progress is > 0 and < 100).Take(10).ToArray()
            : [];

        if (inProgress.Length == 0)
        {
            ContinueSection.Visibility = Visibility.Collapsed;
            return;
        }

        ContinueSection.Visibility = Visibility.Visible;
        foreach (var film in inProgress)
        {
            const int cardW = 254;
            const int cardH = 143;
            var stack = new StackPanel { Width = cardW, Spacing = 6 };
            var frame = new Border
            {
                Height = cardH,
                CornerRadius = new CornerRadius(12),
                Background = Tint(255, 19, 28, 43),
                BorderBrush = Tint(32, 255, 255, 255),
                BorderThickness = new Thickness(1)
            };
            var grid = new Grid();
            if (File.Exists(film.Poster))
            {
                grid.Children.Add(new Image
                {
                    Source = new BitmapImage { DecodePixelWidth = cardW * 2, UriSource = new Uri(film.Poster) },
                    Stretch = Stretch.UniformToFill
                });
            }
            else
            {
                grid.Children.Add(new FontIcon { Glyph = "\uE714", FontSize = 32, Foreground = Tint(130, 148, 163, 184) });
            }

            grid.Children.Add(MakeBottomScrim(68));

            var playBtn = new Button
            {
                Width = 42,
                Height = 42,
                CornerRadius = new CornerRadius(21),
                Padding = new Thickness(0),
                Background = Tint(215, 11, 17, 27),
                BorderBrush = Tint(110, 45, 212, 191),
                BorderThickness = new Thickness(1.5),
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
                Content = new FontIcon { Glyph = "\uE768", FontSize = 16, Foreground = Tint(255, 94, 234, 212) }
            };
            ToolTipService.SetToolTip(playBtn, $"继续播放 {film.Title}");
            playBtn.Click += async (_, _) => await RequestAsync("play", film.Id);
            grid.Children.Add(playBtn);

            if (!string.IsNullOrWhiteSpace(film.Time))
            {
                grid.Children.Add(new Border
                {
                    Background = Tint(190, 8, 13, 21),
                    CornerRadius = new CornerRadius(6),
                    Padding = new Thickness(6, 2, 6, 2),
                    Margin = new Thickness(0, 0, 8, 10),
                    HorizontalAlignment = HorizontalAlignment.Right,
                    VerticalAlignment = VerticalAlignment.Bottom,
                    Child = new TextBlock { Text = film.Time, FontSize = 11, Foreground = Tint(255, 241, 245, 249) }
                });
            }

            grid.Children.Add(new Border
            {
                Height = 4,
                Background = Tint(60, 255, 255, 255),
                VerticalAlignment = VerticalAlignment.Bottom,
                Child = new Border
                {
                    Height = 4,
                    Width = cardW * film.Progress / 100.0,
                    Background = Tint(255, 45, 212, 191),
                    HorizontalAlignment = HorizontalAlignment.Left
                }
            });

            frame.Child = grid;
            frame.PointerEntered += (_, _) => frame.BorderBrush = Tint(140, 45, 212, 191);
            frame.PointerExited += (_, _) => frame.BorderBrush = Tint(32, 255, 255, 255);
            stack.Children.Add(frame);

            var title = new TextBlock
            {
                Text = film.Title,
                FontSize = 13,
                FontWeight = FontWeights.SemiBold,
                Foreground = Tint(255, 241, 245, 249),
                TextTrimming = TextTrimming.CharacterEllipsis
            };
            stack.Children.Add(title);
            stack.Children.Add(new TextBlock
            {
                Text = $"已看 {film.Progress}%  ·  {film.Site ?? film.Info}",
                FontSize = 11,
                Foreground = Tint(255, 142, 162, 184),
                TextTrimming = TextTrimming.CharacterEllipsis
            });
            ContinueRow.Children.Add(stack);
        }
    }

    private void MainScroll_SizeChanged(object sender, SizeChangedEventArgs e)
        => LayoutWall(e.NewSize.Width, force: false);

    private void LayoutWall(double available, bool force)
    {
        if (available < 120) return;
        var usable = available - 16;
        bool landscape = _aspectMode switch
        {
            "wide" => true,
            "poster" => false,
            _ => _items.Any(f => f.Personal)
        };
        const int gap = 16;
        int minCol = landscape ? 256 : 178;
        int columns = Math.Max(1, (int)((usable + gap) / (minCol + gap)));
        int width = Math.Max(150, (int)((usable - gap * (columns - 1)) / columns));

        if (!force && columns == _lastColumns && Math.Abs(width - _lastTileWidth) < 8) return;
        _lastColumns = columns;
        _lastTileWidth = width;

        WallRows.Children.Clear();
        for (int i = 0; i < _items.Length; i += columns)
        {
            var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = gap };
            for (int c = 0; c < columns && i + c < _items.Length; c++)
                row.Children.Add(CreateMediaCard(_items[i + c], width, landscape));
            WallRows.Children.Add(row);
        }
    }

    private FrameworkElement CreateMediaCard(CinemaItem film, int width, bool landscape)
    {
        var height = Math.Round(width * (landscape ? 9.0 / 16.0 : 1.46));
        var stack = new StackPanel { Width = width, Spacing = 7 };

        var frame = new Border
        {
            Height = height,
            CornerRadius = new CornerRadius(14),
            Background = Tint(255, 19, 28, 43),
            BorderBrush = Tint(30, 255, 255, 255),
            BorderThickness = new Thickness(1)
        };

        var panel = new Grid();
        if (File.Exists(film.Poster))
        {
            panel.Children.Add(new Image
            {
                Source = new BitmapImage { DecodePixelWidth = width * 2, UriSource = new Uri(film.Poster) },
                Stretch = landscape && !film.Personal ? Stretch.Uniform : Stretch.UniformToFill
            });
        }
        else
        {
            var placeholder = new StackPanel
            {
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
                Spacing = 6
            };
            placeholder.Children.Add(new FontIcon { Glyph = "\uE714", FontSize = 34, Foreground = Tint(150, 94, 234, 212) });
            placeholder.Children.Add(new TextBlock
            {
                Text = film.Personal ? "个人视频" : "暂无封面",
                FontSize = 11,
                Foreground = Tint(160, 148, 163, 184),
                HorizontalAlignment = HorizontalAlignment.Center
            });
            panel.Children.Add(placeholder);
        }

        panel.Children.Add(MakeBottomScrim(74));

        // Main card click surface (opens group or immersive detail overlay)
        var open = new Button
        {
            Padding = new Thickness(0),
            BorderThickness = new Thickness(0),
            Background = Tint(0, 0, 0, 0),
            HorizontalAlignment = HorizontalAlignment.Stretch,
            VerticalAlignment = VerticalAlignment.Stretch
        };
        ToolTipService.SetToolTip(open, film.Title + (film.Group.Length > 0 ? " · 查看分集或版本" : " · 查看详情"));
        AutomationProperties.SetName(open, film.Title);
        open.Click += async (_, _) =>
        {
            if (film.Group.Length > 0)
            {
                _group = film.Group;
                _offset = 0;
                await RequestAsync("list");
            }
            else
            {
                ShowDetail(film);
            }
        };
        panel.Children.Add(open);

        // Top-left frosted quality/group badge
        if (!string.IsNullOrWhiteSpace(film.Badge))
        {
            panel.Children.Add(new Border
            {
                Background = Tint(190, 9, 14, 23),
                BorderBrush = Tint(46, 255, 255, 255),
                BorderThickness = new Thickness(1),
                CornerRadius = new CornerRadius(7),
                Padding = new Thickness(7, 2, 7, 2),
                Margin = new Thickness(9, 9, 0, 0),
                HorizontalAlignment = HorizontalAlignment.Left,
                VerticalAlignment = VerticalAlignment.Top,
                IsHitTestVisible = false,
                Child = new TextBlock
                {
                    Text = film.Badge,
                    FontSize = 10,
                    FontWeight = FontWeights.Bold,
                    Foreground = Tint(255, 94, 234, 212)
                }
            });
        }

        // Bottom-right duration pill
        if (!string.IsNullOrWhiteSpace(film.Time))
        {
            panel.Children.Add(new Border
            {
                Background = Tint(196, 8, 13, 21),
                CornerRadius = new CornerRadius(6),
                Padding = new Thickness(7, 2, 7, 2),
                Margin = new Thickness(0, 0, 9, 10),
                HorizontalAlignment = HorizontalAlignment.Right,
                VerticalAlignment = VerticalAlignment.Bottom,
                IsHitTestVisible = false,
                Child = new TextBlock
                {
                    Text = film.Time,
                    FontSize = 11,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = Tint(255, 241, 245, 249)
                }
            });
        }

        // Progress bar at bottom edge
        if (film.Progress > 0)
        {
            panel.Children.Add(new Border
            {
                Height = 4,
                Background = Tint(55, 255, 255, 255),
                VerticalAlignment = VerticalAlignment.Bottom,
                IsHitTestVisible = false,
                Child = new Border
                {
                    Height = 4,
                    Width = width * film.Progress / 100.0,
                    Background = Tint(255, 45, 212, 191),
                    HorizontalAlignment = HorizontalAlignment.Left
                }
            });
        }

        CheckBox? check = null;
        Button? play = null;
        if (film.Group.Length == 0)
        {
            play = new Button
            {
                Width = 36,
                Height = 36,
                CornerRadius = new CornerRadius(18),
                Padding = new Thickness(0),
                Background = Tint(235, 45, 212, 191),
                BorderThickness = new Thickness(0),
                Margin = new Thickness(10),
                Opacity = 0.9,
                HorizontalAlignment = HorizontalAlignment.Left,
                VerticalAlignment = VerticalAlignment.Bottom,
                Content = new FontIcon { Glyph = "\uE768", FontSize = 14, Foreground = Tint(255, 6, 20, 24) }
            };
            ToolTipService.SetToolTip(play, film.Progress is > 0 and < 100 ? "继续播放" : "使用内置 mpv 播放");
            play.Click += async (_, _) => await RequestAsync("play", film.Id);
            panel.Children.Add(play);

            check = new CheckBox
            {
                HorizontalAlignment = HorizontalAlignment.Right,
                VerticalAlignment = VerticalAlignment.Top,
                MinWidth = 28,
                Width = 28,
                Margin = new Thickness(6),
                IsChecked = _selected.Contains(film.Id),
                Opacity = _selected.Contains(film.Id) ? 1.0 : 0.0
            };
            ToolTipService.SetToolTip(check, "勾选以批量整理");
            check.Click += (_, _) =>
            {
                if (check.IsChecked == true) _selected.Add(film.Id);
                else _selected.Remove(film.Id);
                check.Opacity = check.IsChecked == true ? 1.0 : 0.85;
                UpdateSelection();
            };
            panel.Children.Add(check);
        }

        frame.Child = panel;
        frame.PointerEntered += (_, _) =>
        {
            frame.BorderBrush = Tint(150, 45, 212, 191);
            if (play is not null) play.Opacity = 1.0;
            if (check is not null) check.Opacity = 1.0;
        };
        frame.PointerExited += (_, _) =>
        {
            frame.BorderBrush = Tint(30, 255, 255, 255);
            if (play is not null) play.Opacity = 0.88;
            if (check is not null && check.IsChecked != true) check.Opacity = 0.0;
        };
        stack.Children.Add(frame);

        var titleRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 5, Margin = new Thickness(2, 0, 2, 0) };
        if (film.Favorite)
        {
            titleRow.Children.Add(new TextBlock
            {
                Text = "♥",
                FontSize = 13,
                Foreground = Tint(255, 251, 113, 133),
                VerticalAlignment = VerticalAlignment.Center
            });
        }
        var titleText = new TextBlock
        {
            Text = film.Title,
            FontSize = 14,
            FontWeight = FontWeights.SemiBold,
            Foreground = Tint(255, 241, 245, 249),
            MaxLines = 1,
            TextTrimming = TextTrimming.CharacterEllipsis
        };
        ToolTipService.SetToolTip(titleText, film.Title);
        titleRow.Children.Add(titleText);
        stack.Children.Add(titleRow);

        stack.Children.Add(new TextBlock
        {
            Text = film.Info,
            FontSize = 12,
            Foreground = Tint(255, 138, 158, 180),
            Margin = new Thickness(2, -3, 2, 0),
            TextTrimming = TextTrimming.CharacterEllipsis
        });

        return stack;
    }

    private void ShowDetail(CinemaItem item)
    {
        _detailItem = item;
        DetailBackdrop.Source = File.Exists(item.Poster)
            ? new BitmapImage { DecodePixelWidth = 1280, UriSource = new Uri(item.Poster) }
            : null;

        DetailTopBadges.Children.Clear();
        DetailTopBadges.Children.Add(MakePill(
            item.Personal ? "个人视频" : "影视库",
            Tint(46, 45, 212, 191), Tint(255, 94, 234, 212)));
        if (!string.IsNullOrWhiteSpace(item.Badge))
            DetailTopBadges.Children.Add(MakePill(item.Badge, Tint(36, 255, 255, 255), Tint(255, 248, 250, 252)));
        if (!string.IsNullOrWhiteSpace(item.Site))
            DetailTopBadges.Children.Add(MakePill(item.Site, Tint(30, 255, 255, 255), Tint(255, 203, 213, 225)));

        DetailTitle.Text = item.Title;
        DetailSubtitle.Text = item.Info;
        DetailPlayLabel.Text = item.Progress is > 0 and < 100 ? "继续影院播放 (mpv)" : "影院播放 (mpv)";
        DetailFavIcon.Glyph = item.Favorite ? "\uEB52" : "\uEB51";
        DetailFavIcon.Foreground = item.Favorite ? Tint(255, 251, 113, 133) : Tint(255, 255, 255, 255);
        DetailFavText.Text = item.Favorite ? "已收藏" : "收藏";

        var canDirectStream = Guid.TryParse(item.SiteId, out var sid) && _app.GetClient(sid) is not null && !string.IsNullOrEmpty(item.Path);
        DetailPreviewBtn.Visibility = canDirectStream ? Visibility.Visible : Visibility.Collapsed;
        DetailOpenDirBtn.Visibility = canDirectStream ? Visibility.Visible : Visibility.Collapsed;

        // Technical specs chips
        DetailSpecsRows.Children.Clear();
        var specs = new List<(string Label, string Value)>();
        if (!string.IsNullOrWhiteSpace(item.Resolution)) specs.Add(("分辨率", item.Resolution));
        if (!string.IsNullOrWhiteSpace(item.Fps)) specs.Add(("帧率", item.Fps));
        if (!string.IsNullOrWhiteSpace(item.Codec)) specs.Add(("视频编码", item.Codec));
        if (!string.IsNullOrWhiteSpace(item.Audio)) specs.Add(("音频", item.Audio));
        if (!string.IsNullOrWhiteSpace(item.Time)) specs.Add(("时长", item.Time));
        if (!string.IsNullOrWhiteSpace(item.Size)) specs.Add(("体积", item.Size));
        if (!string.IsNullOrWhiteSpace(item.Date)) specs.Add(("日期", item.Date));
        if (!string.IsNullOrWhiteSpace(item.Site)) specs.Add(("网盘来源", item.Site));

        if (specs.Count == 0) specs.Add(("摘要", item.Info));

        for (int i = 0; i < specs.Count; i += 4)
        {
            var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
            for (int j = 0; j < 4 && i + j < specs.Count; j++)
            {
                var (k, v) = specs[i + j];
                var chip = new Border
                {
                    Background = Tint(255, 19, 28, 43),
                    BorderBrush = Tint(28, 255, 255, 255),
                    BorderThickness = new Thickness(1),
                    CornerRadius = new CornerRadius(10),
                    Padding = new Thickness(14, 9, 14, 9),
                    MinWidth = 128
                };
                var chipStack = new StackPanel { Spacing = 2 };
                chipStack.Children.Add(new TextBlock { Text = k, FontSize = 11, Foreground = Tint(255, 128, 148, 171) });
                chipStack.Children.Add(new TextBlock { Text = v, FontSize = 13, FontWeight = FontWeights.SemiBold, Foreground = Tint(255, 238, 245, 252) });
                chip.Child = chipStack;
                row.Children.Add(chip);
            }
            DetailSpecsRows.Children.Add(row);
        }

        DetailPlotText.Text = !string.IsNullOrWhiteSpace(item.Plot)
            ? item.Plot
            : item.Detail;
        DetailPathText.Text = !string.IsNullOrWhiteSpace(item.Path) ? item.Path : item.Info;
        DetailRecordedText.Text = !string.IsNullOrWhiteSpace(item.Recorded)
            ? $"拍摄 / 录制时间：{item.Recorded}"
            : item.Progress > 0 ? $"当前观看进度：{item.Progress}%" : "本地 NFO 与元数据已就绪";

        DetailTmdbCard.Visibility = item.Personal ? Visibility.Collapsed : Visibility.Visible;
        DetailCorrectionBox.Text = "";
        DetailOverlay.Visibility = Visibility.Visible;
    }

    private void CloseDetail_Click(object sender, RoutedEventArgs e)
    {
        DetailOverlay.Visibility = Visibility.Collapsed;
        _detailItem = null;
    }

    private async void DetailPlayMpv_Click(object sender, RoutedEventArgs e)
    {
        if (_detailItem is null) return;
        await RequestAsync("play", _detailItem.Id);
    }

    private async void DetailQuickPreview_Click(object sender, RoutedEventArgs e)
    {
        if (_detailItem is null) return;
        if (!Guid.TryParse(_detailItem.SiteId, out var siteId) || _app.GetClient(siteId) is not { } client || string.IsNullOrEmpty(_detailItem.Path))
            return;
        try
        {
            var full = await client.GetItemAsync(_detailItem.Path);
            var win = new VideoPlayerWindow(client, full);
            win.Activate();
        }
        catch (Exception ex)
        {
            SetNotice($"打开预览窗口失败：{ex.Message}");
        }
    }

    private async void DetailFav_Click(object sender, RoutedEventArgs e)
    {
        if (_detailItem is null) return;
        await RequestAsync("fav", _detailItem.Id);
    }

    private void DetailOpenFolder_Click(object sender, RoutedEventArgs e)
    {
        if (_detailItem is null) return;
        if (!Guid.TryParse(_detailItem.SiteId, out var siteId) || string.IsNullOrEmpty(_detailItem.Path))
            return;
        var dir = OpenListPath.Parent(_detailItem.Path);
        _app.SelectedSiteId = siteId;
        DetailOverlay.Visibility = Visibility.Collapsed;
        App.MainAppWindow?.NavigateToTag("files");
        _ = _app.LoadDirectoryAsync(dir, recordHistory: true, refresh: false);
    }

    private void CopyDetailPath_Click(object sender, RoutedEventArgs e)
    {
        if (_detailItem is null || string.IsNullOrEmpty(_detailItem.Path)) return;
        UiHelpers.CopyToClipboard(_detailItem.Path);
        _app.PostInfo("已复制云端文件路径");
    }

    private async void DetailLockMatch_Click(object sender, RoutedEventArgs e)
    {
        if (_detailItem is null) return;
        var id = _detailItem.Id;
        var text = DetailCorrectionBox.Text;
        DetailOverlay.Visibility = Visibility.Collapsed;
        _detailItem = null;
        ResetView();
        await RequestAsync("match", id, text);
    }

    private async void HeroPlay_Click(object sender, RoutedEventArgs e)
    {
        if (_heroItem is null) return;
        if (_heroItem.Group.Length > 0)
        {
            _group = _heroItem.Group;
            _offset = 0;
            await RequestAsync("list");
        }
        else
        {
            await RequestAsync("play", _heroItem.Id);
        }
    }

    private async void HeroDetail_Click(object sender, RoutedEventArgs e)
    {
        if (_heroItem is null) return;
        if (_heroItem.Group.Length > 0)
        {
            _group = _heroItem.Group;
            _offset = 0;
            await RequestAsync("list");
        }
        else
        {
            ShowDetail(_heroItem);
        }
    }

    private async void HeroFav_Click(object sender, RoutedEventArgs e)
    {
        if (_heroItem is null) return;
        await RequestAsync("fav", _heroItem.Id);
    }

    private static Border MakePill(string text, SolidColorBrush bg, SolidColorBrush fg) => new()
    {
        Background = bg,
        CornerRadius = new CornerRadius(10),
        Padding = new Thickness(10, 3, 10, 3),
        Child = new TextBlock { Text = text, FontSize = 11, FontWeight = FontWeights.SemiBold, Foreground = fg }
    };

    private static Grid MakeBottomScrim(double height)
    {
        var gradient = new LinearGradientBrush
        {
            StartPoint = new Windows.Foundation.Point(0, 0),
            EndPoint = new Windows.Foundation.Point(0, 1)
        };
        gradient.GradientStops.Add(new GradientStop { Offset = 0, Color = Windows.UI.Color.FromArgb(0, 0, 0, 0) });
        gradient.GradientStops.Add(new GradientStop { Offset = 1, Color = Windows.UI.Color.FromArgb(205, 6, 10, 18) });
        return new Grid
        {
            VerticalAlignment = VerticalAlignment.Bottom,
            Height = height,
            Background = gradient,
            IsHitTestVisible = false
        };
    }

    private static SolidColorBrush Tint(byte a, byte r, byte g, byte b)
        => new(Windows.UI.Color.FromArgb(a, r, g, b));

    private void Kind_Changed(object sender, SelectionChangedEventArgs e)
    {
        if (PersonalOptions == null || FilmOptions == null) return;
        PersonalOptions.Visibility = Kind.SelectedIndex == 0 ? Visibility.Visible : Visibility.Collapsed;
        FilmOptions.Visibility = Kind.SelectedIndex == 1 ? Visibility.Visible : Visibility.Collapsed;
    }

    private async Task<bool> ConfirmAsync(string title, string description)
    {
        var d = new ContentDialog
        {
            XamlRoot = XamlRoot,
            Title = title,
            PrimaryButtonText = "确认执行",
            CloseButtonText = "取消",
            Content = new ScrollViewer
            {
                MaxHeight = 360,
                Content = new TextBlock
                {
                    Text = description,
                    TextWrapping = TextWrapping.Wrap,
                    IsTextSelectionEnabled = true
                }
            }
        };
        return await d.ShowAsync() == ContentDialogResult.Primary;
    }

    private void UpdateSelection()
    {
        Organize.Content = $"整理 ({_selected.Count})";
        Organize.IsEnabled = _selected.Count != 0;
        Organize.Background = _selected.Count > 0 ? Tint(44, 45, 212, 191) : Tint(22, 255, 255, 255);
    }

    private void ResetView() { _offset = 0; _group = ""; }
    private void Pause_Click(object sender, RoutedEventArgs e) { _pause = true; PauseBtn.Content = "正在暂停"; }
    private void Manage_Click(object sender, RoutedEventArgs e) => SettingsPanel.Visibility = Manage.IsChecked == true ? Visibility.Visible : Visibility.Collapsed;
    private async void Query_Submitted(AutoSuggestBox sender, AutoSuggestBoxQuerySubmittedEventArgs args) { ResetView(); await RequestAsync("list"); }
    private async void Back_Click(object sender, RoutedEventArgs e) { ResetView(); await RequestAsync("list"); }
    private async void Refresh_Click(object sender, RoutedEventArgs e) => await RequestAsync("list");
    private async void Add_Click(object sender, RoutedEventArgs e) { ResetView(); await RequestAsync("add"); }
    private async void Prev_Click(object sender, RoutedEventArgs e) { _offset -= 60; await RequestAsync("list"); }
    private async void Next_Click(object sender, RoutedEventArgs e) { _offset += 60; await RequestAsync("list"); }
    private async void Organize_Click(object sender, RoutedEventArgs e) => await RequestAsync("organize", value: (string)((MenuFlyoutItem)sender).Tag);
}
