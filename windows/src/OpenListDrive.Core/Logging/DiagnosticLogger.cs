using System.Text.RegularExpressions;

namespace OpenListDrive.Core.Logging;

/// <summary>
/// Thread-safe diagnostic logger that automatically redacts tokens, passwords, and Authorization headers.
/// </summary>
public sealed class DiagnosticLogger
{
    public static DiagnosticLogger Shared { get; } = new();

    private readonly object _gate = new();
    private string _logFilePath;

    private static readonly Regex SecretPattern = new(
        @"(Authorization:\s*[^\s""]+|""(password|token|refresh_token|access_token|secret|cookie)""\s*:\s*""[^""]*""|eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,})",
        RegexOptions.IgnoreCase | RegexOptions.Compiled);

    private DiagnosticLogger()
    {
        var dir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "OpenListDrive", "Logs");
        Directory.CreateDirectory(dir);
        _logFilePath = Path.Combine(dir, "openlistdrive.log");
    }

    public void ConfigureLogDirectory(string directory)
    {
        lock (_gate)
        {
            Directory.CreateDirectory(directory);
            _logFilePath = Path.Combine(directory, "openlistdrive.log");
        }
    }

    public void Info(string category, string message) => Write("INFO", category, message);
    public void Warn(string category, string message) => Write("WARN", category, message);
    public void Error(string category, string message) => Write("ERROR", category, message);

    public static string RedactSecrets(string input)
        => SecretPattern.Replace(input, "[REDACTED]");

    private void Write(string level, string category, string message)
    {
        var line = $"{DateTimeOffset.UtcNow:O} [{level}] [{category}] {RedactSecrets(message)}{Environment.NewLine}";
        lock (_gate)
        {
            try
            {
                if (File.Exists(_logFilePath) && new FileInfo(_logFilePath).Length > 10 * 1024 * 1024)
                {
                    var rotated = _logFilePath + ".1";
                    if (File.Exists(rotated)) File.Delete(rotated);
                    File.Move(_logFilePath, rotated);
                }
                File.AppendAllText(_logFilePath, line);
            }
            catch { }
        }
    }
}
