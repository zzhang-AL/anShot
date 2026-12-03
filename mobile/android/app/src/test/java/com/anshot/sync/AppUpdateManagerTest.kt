package com.anshot.sync

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

class AppUpdateManagerTest {

    @Test
    fun semVerParsesAndComparesCorrectly() {
        val v110 = AppUpdateManager.SemVer.parse("v1.1.0")!!
        val v111 = AppUpdateManager.SemVer.parse("1.1.1")!!
        val v1210 = AppUpdateManager.SemVer.parse("V1.2.10+build.99")!!
        val v129 = AppUpdateManager.SemVer.parse("1.2.9")!!
        val v120Beta = AppUpdateManager.SemVer.parse("1.2.0-beta.1")!!
        val v12 = AppUpdateManager.SemVer.parse("1.2")!!

        assertTrue(v111 > v110)
        assertTrue(v1210 > v129)
        assertTrue(v12 > v120Beta)
        assertEquals(0, v12.compareTo(AppUpdateManager.SemVer.parse("1.2.0")!!))
        assertNull(AppUpdateManager.SemVer.parse(""))
        assertNull(AppUpdateManager.SemVer.parse("vv1.2.0"))
        assertNull(AppUpdateManager.SemVer.parse("1.2.0-"))
    }

    @Test
    fun extractBuildNumberAndHotfixComparison() {
        assertEquals(67, AppUpdateManager.extractBuildNumber("v1.1.2", "anShot v1.1.2 (build 67)"))
        assertEquals(67, AppUpdateManager.extractBuildNumber("v1.1.2+build.67", ""))
        assertNull(AppUpdateManager.extractBuildNumber("v1.1.2", "anShot v1.1.2"))

        val v112 = AppUpdateManager.SemVer.parse("1.1.2")!!
        assertTrue(AppUpdateManager.isRemoteNewer("1.1.1", 66, v112, 67))
        assertTrue(AppUpdateManager.isRemoteNewer("1.1.2", 66, v112, 67))
        assertFalse(AppUpdateManager.isRemoteNewer("1.1.2", 67, v112, 67))
        assertFalse(AppUpdateManager.isRemoteNewer("1.1.3", 68, v112, 67))
    }

    @Test
    fun parseGitHubReleaseExtractsAndroidApkAndShaSums() {
        val sampleJson = """
            {
              "tag_name": "v1.1.2",
              "name": "anShot v1.1.2 (build 67)",
              "draft": false,
              "prerelease": false,
              "html_url": "https://github.com/zzhang-AL/anShot/releases/tag/v1.1.2",
              "body": "修复 Android 签名与应用内更新",
              "assets": [
                {
                  "name": "anShot-1.1.2.dmg",
                  "size": 4500000,
                  "browser_download_url": "https://github.com/zzhang-AL/anShot/releases/download/v1.1.2/anShot-1.1.2.dmg"
                },
                {
                  "name": "anShot-Sync-Android.apk",
                  "size": 1987654,
                  "browser_download_url": "https://github.com/zzhang-AL/anShot/releases/download/v1.1.2/anShot-Sync-Android.apk"
                },
                {
                  "name": "SHA256SUMS",
                  "size": 256,
                  "browser_download_url": "https://github.com/zzhang-AL/anShot/releases/download/v1.1.2/SHA256SUMS"
                }
              ]
            }
        """.trimIndent()

        val release = AppUpdateManager.parseGitHubRelease(sampleJson)
        assertNotNull(release)
        assertEquals("v1.1.2", release!!.tagName)
        assertEquals(67, release.buildNumber)
        assertEquals("anShot-Sync-Android.apk", release.apkAssetName)
        assertEquals(1987654L, release.apkSizeBytes)
        assertTrue(release.apkDownloadUrl.endsWith("/anShot-Sync-Android.apk"))
        assertNotNull(release.sha256SumsUrl)
        assertEquals("1.1.2+67", release.releaseKey)
    }

    @Test
    fun parseGitHubReleaseFiltersPerPlatformListAndIgnoresOtherPlatforms() {
        assertEquals(
            AppUpdateManager.SemVer.parse("1.2.0"),
            AppUpdateManager.parseAndroidTagVersion("android-v1.2.0")
        )
        assertEquals(
            AppUpdateManager.SemVer.parse("1.1.3"),
            AppUpdateManager.parseAndroidTagVersion("v1.1.3")
        )
        assertNull(AppUpdateManager.parseAndroidTagVersion("android-latest"))
        assertNull(AppUpdateManager.parseAndroidTagVersion("macos-v2.0.0"))
        assertNull(AppUpdateManager.parseAndroidTagVersion("server-v3.0.0"))

        val mixedListJson = """
            [
              {
                "tag_name": "android-latest",
                "name": "anShot Android Latest (v1.2.0)",
                "draft": false,
                "prerelease": false,
                "html_url": "https://github.com/zzhang-AL/anShot/releases/tag/android-latest",
                "assets": [
                  {
                    "name": "anShot-Sync-Android.apk",
                    "size": 2100000,
                    "browser_download_url": "https://github.com/zzhang-AL/anShot/releases/download/android-latest/anShot-Sync-Android.apk"
                  }
                ]
              },
              {
                "tag_name": "macos-v2.5.0",
                "name": "anShot macOS v2.5.0 (build 99)",
                "draft": false,
                "prerelease": false,
                "html_url": "https://github.com/zzhang-AL/anShot/releases/tag/macos-v2.5.0",
                "assets": [
                  {
                    "name": "anShot-2.5.0.dmg",
                    "size": 5000000,
                    "browser_download_url": "https://github.com/zzhang-AL/anShot/releases/download/macos-v2.5.0/anShot-2.5.0.dmg"
                  }
                ]
              },
              {
                "tag_name": "android-v1.9.0-beta.1",
                "name": "anShot Android v1.9.0-beta.1 (build 95)",
                "draft": false,
                "prerelease": true,
                "html_url": "https://github.com/zzhang-AL/anShot/releases/tag/android-v1.9.0-beta.1",
                "assets": [
                  {
                    "name": "anShot-Sync-Android.apk",
                    "size": 2200000,
                    "browser_download_url": "https://github.com/zzhang-AL/anShot/releases/download/android-v1.9.0-beta.1/anShot-Sync-Android.apk"
                  }
                ]
              },
              {
                "tag_name": "android-v1.1.4",
                "name": "anShot Android v1.1.4 (build 69)",
                "draft": false,
                "prerelease": false,
                "html_url": "https://github.com/zzhang-AL/anShot/releases/tag/android-v1.1.4",
                "body": "Android 端同步优化",
                "assets": [
                  {
                    "name": "anShot-Sync-Android.apk",
                    "size": 2050000,
                    "browser_download_url": "https://github.com/zzhang-AL/anShot/releases/download/android-v1.1.4/anShot-Sync-Android.apk"
                  }
                ]
              },
              {
                "tag_name": "android-v1.2.0",
                "name": "anShot Android v1.2.0 (build 75)",
                "draft": false,
                "prerelease": false,
                "html_url": "https://github.com/zzhang-AL/anShot/releases/tag/android-v1.2.0",
                "body": "更高版本正式版",
                "assets": [
                  {
                    "name": "anShot-Sync-Android.apk",
                    "size": 2150000,
                    "browser_download_url": "https://github.com/zzhang-AL/anShot/releases/download/android-v1.2.0/anShot-Sync-Android.apk"
                  }
                ]
              }
            ]
        """.trimIndent()

        val picked = AppUpdateManager.parseGitHubRelease(mixedListJson)
        assertNotNull(picked)
        assertEquals("android-v1.2.0", picked!!.tagName)
        assertEquals("1.2.0", picked.version.toString())
        assertEquals(75, picked.buildNumber)

        val onlyMacJson = """
            [
              {
                "tag_name": "macos-v2.5.0",
                "name": "anShot macOS v2.5.0 (build 99)",
                "draft": false,
                "prerelease": false,
                "assets": [
                  {
                    "name": "anShot-2.5.0.dmg",
                    "size": 5000000,
                    "browser_download_url": "https://github.com/zzhang-AL/anShot/releases/download/macos-v2.5.0/anShot-2.5.0.dmg"
                  }
                ]
              }
            ]
        """.trimIndent()
        assertNull(AppUpdateManager.parseGitHubRelease(onlyMacJson))
    }

    @Test
    fun trustedHostRejectsHttpAndArbitraryDomains() {
        assertTrue(AppUpdateManager.isTrustedDownloadUrl("https://github.com/zzhang-AL/anShot/releases/download/v1.1.2/anShot-Sync-Android.apk"))
        assertTrue(AppUpdateManager.isTrustedDownloadUrl("https://objects.githubusercontent.com/github-production-release-asset/foo.apk"))
        assertFalse(AppUpdateManager.isTrustedDownloadUrl("http://github.com/zzhang-AL/anShot/releases/download/v1.1.2/anShot-Sync-Android.apk"))
        assertFalse(AppUpdateManager.isTrustedDownloadUrl("https://evil.example.com/anShot-Sync-Android.apk"))
    }

    @Test
    fun parseSha256SumsAndVerifyFileHash() {
        val tmp = File.createTempFile("anshot-update-test", ".apk")
        try {
            tmp.writeBytes("anShot-android-apk-payload".toByteArray())
            val actual = AppUpdateManager.computeSha256Hex(tmp)
            val sums = """
                aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa  anShot-1.1.2.dmg
                $actual  *./anShot-Sync-Android.apk
            """.trimIndent()
            val parsed = AppUpdateManager.parseSha256Sums(sums, "anShot-Sync-Android.apk")
            assertEquals(actual, parsed)
            assertNull(AppUpdateManager.parseSha256Sums(sums, "not-found.apk"))
        } finally {
            tmp.delete()
        }
    }
}
