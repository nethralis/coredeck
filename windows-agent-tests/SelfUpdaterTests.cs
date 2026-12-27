using System.Text;
using CoreDeck.Agent.Core.Update;
using Xunit;

namespace CoreDeck.Agent.Tests;

public sealed class SelfUpdaterTests
{
    [Theory]
    [InlineData("v0.6.1", "0.6.0", 1)]
    [InlineData("0.6.0", "v0.6.0", 0)]
    [InlineData("v0.5.4", "0.6.0", -1)]
    [InlineData("0.10.0+12", "0.9.9", 1)]
    [InlineData("1.0.0-beta.1", "0.9.9", 1)]
    public void CompareVersions_HandlesSemVerTagsCorrectly(string left, string right, int expectedSign)
    {
        var cmp = SelfUpdaterService.CompareVersions(left, right);
        Assert.Equal(expectedSign, Math.Sign(cmp));
    }

    [Fact]
    public void ParseReleaseJson_ExtractsWindowsZipAssetDigestAndSha256Companion()
    {
        const string sampleSha = "a1b2c3d4e5f60718293a4b5c6d7e8f901234567890abcdef1234567890abcdef";
        var json = $$"""
            {
              "tag_name": "v0.7.0",
              "html_url": "https://github.com/nethralis/coredeck/releases/tag/v0.7.0",
              "body": "Release notes for v0.7.0",
              "assets": [
                {
                  "name": "CoreDeck-Android.apk",
                  "browser_download_url": "https://example.com/CoreDeck-Android.apk"
                },
                {
                  "name": "CoreDeck-Windows-x64.zip",
                  "browser_download_url": "https://example.com/CoreDeck-Windows-x64.zip",
                  "digest": "sha256:{{sampleSha}}"
                },
                {
                  "name": "CoreDeck-Windows-x64.zip.sha256",
                  "browser_download_url": "https://example.com/CoreDeck-Windows-x64.zip.sha256"
                }
              ]
            }
            """;

        var info = SelfUpdaterService.ParseReleaseJson(json, "0.6.0");
        Assert.NotNull(info);
        Assert.Equal("v0.7.0", info!.TagName);
        Assert.Equal("0.7.0", info.NormalizedVersion);
        Assert.True(info.IsNewerThanCurrent);
        Assert.Equal("https://example.com/CoreDeck-Windows-x64.zip", info.DownloadUrl);
        Assert.Equal(sampleSha, info.ExpectedSha256);
        Assert.Equal("https://example.com/CoreDeck-Windows-x64.zip.sha256", info.Sha256AssetUrl);

        var sameVer = SelfUpdaterService.ParseReleaseJson(json, "0.7.0");
        Assert.NotNull(sameVer);
        Assert.False(sameVer!.IsNewerThanCurrent);
    }

    [Fact]
    public void VerifyFileSha256_PassesValidHashAndRejectsTampering()
    {
        var tempFile = Path.Combine(Path.GetTempPath(), $"coredeck_sha_test_{Guid.NewGuid():N}.bin");
        try
        {
            File.WriteAllBytes(tempFile, Encoding.UTF8.GetBytes("CoreDeck release archive payload"));
            var actual = SelfUpdaterService.ComputeFileSha256(tempFile);

            Assert.True(SelfUpdaterService.VerifyFileSha256(tempFile, actual));
            Assert.True(SelfUpdaterService.VerifyFileSha256(tempFile, $"sha256:{actual.ToUpperInvariant()}"));
            Assert.False(SelfUpdaterService.VerifyFileSha256(tempFile, new string('0', 64)));
        }
        finally
        {
            try { if (File.Exists(tempFile)) File.Delete(tempFile); } catch { }
        }
    }

    [Fact]
    public void BuildUpdaterPowerShellScript_IncludesGracefulWaitCopyAndRestart()
    {
        var script = SelfUpdaterService.BuildUpdaterPowerShellScript(
            targetPid: 12345,
            sourceDir: @"C:\Temp\src",
            installDir: @"C:\CoreDeck",
            stagingRoot: @"C:\Temp\stage");

        Assert.Contains("$targetPid = 12345", script);
        Assert.Contains("Get-Process -Id $targetPid", script);
        Assert.Contains("Copy-Item", script);
        Assert.Contains("CoreDeck.Agent.exe", script);
        Assert.Contains("Start-Process", script);
    }
}
