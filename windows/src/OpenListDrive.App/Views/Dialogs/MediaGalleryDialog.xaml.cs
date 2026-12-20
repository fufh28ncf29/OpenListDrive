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
        Opened += (_, _) =>
        {
            ResizeGallery(XamlRoot, null);
            XamlRoot.Changed += ResizeGallery;
            _ = LoadCurrentAsync();
        };
        Closed += (_, _) =>
        {
            XamlRoot.Changed -= ResizeGallery;
            _loadCts?.Cancel();
        };
    }

    private void CloseGallery(object sender, RoutedEventArgs e) => Hide();

    private void ResizeGallery(XamlRoot root, XamlRootChangedEventArgs? args)
    {
        GalleryBody.Width = Math.Clamp(root.Size.Width - 112, 1, 1120);
        GalleryBody.Height = Math.Clamp(root.Size.Height - 180, 1, 710);
    }

    private void FitPhoto(object sender, SizeChangedEventArgs e)
    {
        // A zoomable scroll viewer measures its child with unbounded space.
        if (PreviewImage == null || e.NewSize.Width <= 0 || e.NewSize.Height <= 0) return;
        PreviewImage.Width = Math.Floor(e.NewSize.Width);
        PreviewImage.Height = Math.Floor(e.NewSize.Height);
        ImageZoomViewer.ChangeView(0, 0, 1f, true);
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
        => ZoomResetBtn.Content = ImageZoomViewer.ZoomFactor <= 1.001f ? "适应" : $"{Math.Round(ImageZoomViewer.ZoomFactor * 100)}%";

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
        MetaInfoText.Text = $"{UiHelpers.FormatBytes(item.Size)}  •  {item.Path}  •  双击或 Ctrl + 滚轮缩放";
        PrevButton.IsEnabled = _images.Count > 1;
        NextButton.IsEnabled = _images.Count > 1;

        ImageZoomViewer.ChangeView(0, 0, 1.0f, true);
        ZoomResetBtn.Content = "适应";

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
            var bitmap = await UiHelpers.CreateBitmapFromBytesAsync(bytes);
            if (ct.IsCancellationRequested) return;
            PreviewImage.Source = bitmap;
            ImageZoomViewer.ChangeView(0, 0, 1f, true);
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
        catch (Exception ex)
        {
            if (ct.IsCancellationRequested) return;
            ErrorText.Text = $"无法加载图片：{ex.Message}";
            ErrorText.Visibility = Visibility.Visible;
        }
        finally
        {
            if (!ct.IsCancellationRequested) LoadingRing.IsActive = false;
        }
    }
}
