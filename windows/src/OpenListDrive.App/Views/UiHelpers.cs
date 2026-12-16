using Microsoft.UI.Xaml.Media.Imaging;
using Windows.ApplicationModel.DataTransfer;
using Windows.Storage.Pickers;
using Windows.Storage.Streams;
using WinRT.Interop;

namespace OpenListDrive.App.Views;

internal static class UiHelpers
{
    public static string FormatBytes(long bytes)
    {
        if (bytes < 0) return "0 B";
        string[] units = ["B", "KB", "MB", "GB", "TB"];
        double value = bytes;
        var idx = 0;
        while (value >= 1024 && idx < units.Length - 1)
        {
            value /= 1024;
            idx++;
        }
        return idx == 0 ? $"{bytes} B" : $"{value:F1} {units[idx]}";
    }

    public static string FormatSpeed(double bps)
        => bps <= 1 ? "0 B/s" : $"{FormatBytes((long)bps)}/s";

    public static string FormatEta(double? seconds)
    {
        if (seconds is null || double.IsNaN(seconds.Value) || double.IsInfinity(seconds.Value)) return "—";
        var ts = TimeSpan.FromSeconds(Math.Max(0, seconds.Value));
        return ts.TotalHours >= 1 ? $"{(int)ts.TotalHours}h {ts.Minutes}m" : ts.TotalMinutes >= 1 ? $"{ts.Minutes}m {ts.Seconds}s" : $"{ts.Seconds}s";
    }

    public static void CopyToClipboard(string text)
    {
        var pkg = new DataPackage();
        pkg.SetText(text);
        Clipboard.SetContent(pkg);
    }

    public static async Task<string?> PickFolderAsync()
    {
        if (App.MainAppWindow is null) return null;
        var picker = new FolderPicker();
        picker.FileTypeFilter.Add("*");
        InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(App.MainAppWindow));
        var folder = await picker.PickSingleFolderAsync();
        return folder?.Path;
    }

    public static async Task<IReadOnlyList<string>> PickFilesAsync()
    {
        if (App.MainAppWindow is null) return [];
        var picker = new FileOpenPicker();
        picker.FileTypeFilter.Add("*");
        InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(App.MainAppWindow));
        var files = await picker.PickMultipleFilesAsync();
        return files.Select(f => f.Path).ToList();
    }

    public static async Task<BitmapImage?> CreateBitmapFromBytesAsync(byte[] bytes, int decodePixelWidth = 0)
    {
        if (bytes.Length == 0) return null;
        using var stream = new InMemoryRandomAccessStream();
        using var writer = new DataWriter(stream.GetOutputStreamAt(0));
        writer.WriteBytes(bytes);
        await writer.StoreAsync();
        stream.Seek(0);
        var bmp = new BitmapImage();
        if (decodePixelWidth > 0)
        {
            bmp.DecodePixelWidth = decodePixelWidth;
            bmp.DecodePixelType = DecodePixelType.Logical;
        }
        await bmp.SetSourceAsync(stream);
        return bmp;
    }
}
