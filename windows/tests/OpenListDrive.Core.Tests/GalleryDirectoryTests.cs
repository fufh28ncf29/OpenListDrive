using OpenListDrive.Core.Storage;
using Xunit;

namespace OpenListDrive.Core.Tests;

public sealed class GalleryDirectoryTests
{
    [Fact]
    public async Task GalleryUsesSiteScopedDirectoryLinksAndSurvivesEvictionAndInterruptedRebuild()
    {
        var root = Directory.CreateTempSubdirectory();
        var site = Guid.NewGuid();
        var other = Guid.NewGuid();
        var file = Path.Combine(root.FullName, "index.db");
        using var db = new MetadataDatabase(file);
        const string path = "/same.jpg";
        db.WriteGallery("sources", new[] { new MetadataDatabase.GalleryRow(site, path, "favorite") });
        await db.SaveDirectoryListingAsync(other, "/", new("/", new[] {
            new OpenListDrive.Core.Models.RemoteFileItem(Name: "same.jpg", Path: path, ParentPath: "/", Size: 23,
                IsDir: false, Modified: null, Created: null, Sign: "foreign", Thumb: "", Provider: "test")
        }, 1, "test", false));
        Assert.Empty(Assert.Single(db.ReadGallery().Rows).Sign);
        await db.SaveDirectoryListingAsync(site, "/", new("/", new[] {
            new OpenListDrive.Core.Models.RemoteFileItem(Name: "same.jpg", Path: path, ParentPath: "/", Size: 23,
                IsDir: false, Modified: null, Created: null, Sign: "own", Thumb: "", Provider: "test")
        }, 1, "test", false));
        Assert.Equal("own", Assert.Single(db.ReadGallery().Rows).Sign);
        IEnumerable<MetadataDatabase.GalleryRow> Interrupted()
        {
            yield return new(site, path, "changed");
            throw new OperationCanceledException();
        }
        Assert.Throws<OperationCanceledException>(() => db.WriteGallery("new", Interrupted()));
        Assert.Equal("sources", db.ReadGallery().Sources);
        await db.ClearLocalIndexAsync(site);
        var row = Assert.Single(db.ReadGallery().Rows);
        Assert.Empty(row.Sign);
        Assert.Equal("favorite", row.Details);
    }
}
