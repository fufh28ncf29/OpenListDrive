using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using OpenListDrive.Core.Models;
using OpenListDrive.SDK;
using Windows.System;

namespace OpenListDrive.App.Views.Dialogs;

/// <summary>
/// Full gallery image viewer with Left/Right navigation and continuous 1x–6x zoom/pan
/// (Ctrl+wheel, touchpad pinch, +/- buttons, double-click toggle).
/// </summary>
public sealed partial class MediaGalleryDialog : ContentDialog
{
    private readonly OpenListClient _client;
    private readonly IReadOnlyList<RemoteFileItem> _images;
    private int _currentIndex;
    private CancellationTokenSource? _loadCts;

    public MediaGalleryDialog(OpenListClient client, IReadOnlyList<RemoteFileItem> images, int initialIndex)
    {
        _client = client;
        _images = images;
        _currentIndex = Math.Clamp(initialIndex, 0, Math.Max(0, images.Count - 1));
        InitializeComponent();
        Loaded += (_, _) => _ = LoadCurrentAsync();
    }

    private void PrevButton_Click(object sender, RoutedEventArgs e) => Step(-1);
    private void NextButton_Click(object sender, RoutedEventArgs e) => Step(1);

    private void ZoomIn_Click(object sender, RoutedEventArgs e)
    {
        var next = Math.Min(6.0f, ImageZoomViewer.ZoomFactor + 0.5f);
        ImageZoomViewer.ChangeView(null, null, next);
    }

    private void ZoomOut_Click(object sender, RoutedEventArgs e)
    {
        var next = Math.Max(1.0f, ImageZoomViewer.ZoomFactor - 0.5f);
        ImageZoomViewer.ChangeView(null, null, next);
    }

    private void ZoomReset_Click(object sender, RoutedEventArgs e)
        => ImageZoomViewer.ChangeView(0, 0, 1.0f);

    private void ImageZoomViewer_ViewChanged(object sender, ScrollViewerViewChangedEventArgs e)
        => ZoomResetBtn.Content = $"{Math.Round(ImageZoomViewer.ZoomFactor * 100)}%";

    private void ImageZoomViewer_DoubleTapped(object sender, DoubleTappedRoutedEventArgs e)
    {
        var next = ImageZoomViewer.ZoomFactor > 1.05f ? 1.0f : 2.5f;
        ImageZoomViewer.ChangeView(null, null, next);
    }

    private void Dialog_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Left)
        {
            Step(-1);
            e.Handled = true;
        }
        else if (e.Key == VirtualKey.Right)
        {
            Step(1);
            e.Handled = true;
        }
        else if (e.Key == VirtualKey.Add)
        {
            ZoomIn_Click(this, new RoutedEventArgs());
            e.Handled = true;
        }
        else if (e.Key == VirtualKey.Subtract)
        {
            ZoomOut_Click(this, new RoutedEventArgs());
            e.Handled = true;
        }
        else if (e.Key == VirtualKey.Number0)
        {
            ZoomReset_Click(this, new RoutedEventArgs());
            e.Handled = true;
        }
    }

    private void Step(int delta)
    {
        if (_images.Count <= 1) return;
        _currentIndex = (_currentIndex + delta + _images.Count) % _images.Count;
        _ = LoadCurrentAsync();
    }

    private async Task LoadCurrentAsync()
    {
        if (_images.Count == 0) return;
        _loadCts?.Cancel();
        _loadCts = new CancellationTokenSource();
        var ct = _loadCts.Token;

        var item = _images[_currentIndex];
        FileNameText.Text = item.Name;
        CounterText.Text = $"{_currentIndex + 1} / {_images.Count}";
        MetaInfoText.Text = $"{UiHelpers.FormatBytes(item.Size)}  •  {item.Path}  •  双击或滚轮缩放";
        PrevButton.IsEnabled = _images.Count > 1;
        NextButton.IsEnabled = _images.Count > 1;

        ImageZoomViewer.ChangeView(0, 0, 1.0f, true);
        ZoomResetBtn.Content = "100%";

        PreviewImage.Source = null;
        ErrorText.Visibility = Visibility.Collapsed;
        LoadingRing.IsActive = true;

        try
        {
            var full = await _client.GetItemAsync(item.Path, ct: ct);
            var uri = _client.ResolveDownloadUri(full);
            using var http = new HttpClient { Timeout = TimeSpan.FromSeconds(45) };
            using var req = new HttpRequestMessage(HttpMethod.Get, uri);
            if (uri.Host.Equals(_client.BaseUri.Host, StringComparison.OrdinalIgnoreCase) && !string.IsNullOrEmpty(_client.CurrentToken))
                req.Headers.TryAddWithoutValidation("Authorization", _client.CurrentToken);
            using var resp = await http.SendAsync(req, ct);
            resp.EnsureSuccessStatusCode();
            var bytes = await resp.Content.ReadAsByteArrayAsync(ct);
            if (ct.IsCancellationRequested) return;
            PreviewImage.Source = await UiHelpers.CreateBitmapFromBytesAsync(bytes);
        }
        catch (OperationCanceledException) { }
        catch (Exception ex)
        {
            ErrorText.Text = $"无法加载图片：{ex.Message}";
            ErrorText.Visibility = Visibility.Visible;
        }
        finally
        {
            LoadingRing.IsActive = false;
        }
    }
}
