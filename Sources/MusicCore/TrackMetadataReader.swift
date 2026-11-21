import Foundation
import AVFoundation

enum TrackMetadataReader {
    static func readTrack(at url: URL, id: String, useFilenameAsTitle: Bool = true) async throws -> Track {
        let asset = AVURLAsset(url: url)
        guard try await asset.load(.isPlayable) else { throw LibraryError("This file cannot be played.") }
        let assetDuration = try await asset.load(.duration).seconds
        let duration = url.pathExtension.lowercased() == "mp3"
            ? (MP3GaplessInfo.read(url: url)?.duration ?? assetDuration) : assetDuration
        guard duration.isFinite && duration > 0 else { throw LibraryError("Audio duration is unavailable.") }
        var track = Track(id: id, path: url.path,
                          title: useFilenameAsTitle ? url.deletingPathExtension().lastPathComponent : "", duration: duration)
        let metadata = try await asset.load(.metadata)
        for item in metadata {
            let identifier = item.identifier?.rawValue ?? ""
            let key = (item.key as? String) ?? ""
            let common = item.commonKey
            if common == .commonKeyArtwork { continue }
            if common == .commonKeyTitle {
                if let value = try? await item.load(.stringValue), !value.isEmpty { track.title = value }
            } else if common == .commonKeyArtist {
                track.artist = (try? await item.load(.stringValue)) ?? ""
            } else if common == .commonKeyAlbumName {
                track.album = (try? await item.load(.stringValue)) ?? ""
            } else if identifier.contains("TPE2") || identifier.hasSuffix("/TP2") || key == "TP2" || identifier.hasSuffix("aART") || key == "aART" {
                track.albumArtist = (try? await item.load(.stringValue)) ?? ""
            } else if identifier.contains("TRCK") || key == "TRCK" || identifier.hasSuffix("/TRK") || key == "TRK" {
                let pair = numbers((try? await item.load(.stringValue)) ?? "")
                track.trackNumber = pair.0; track.trackTotal = pair.1
            } else if identifier.contains("TPOS") || key == "TPOS" || identifier.hasSuffix("/TPA") || key == "TPA" {
                let pair = numbers((try? await item.load(.stringValue)) ?? "")
                track.discNumber = pair.0; track.discTotal = pair.1
            } else if identifier.hasSuffix("trkn") || key == "trkn" {
                if let data = try? await item.load(.dataValue), data.count >= 6 {
                    track.trackNumber = Int(data[2]) * 256 + Int(data[3]); track.trackTotal = Int(data[4]) * 256 + Int(data[5])
                }
            } else if identifier.hasSuffix("disk") || key == "disk" {
                if let data = try? await item.load(.dataValue), data.count >= 6 {
                    track.discNumber = Int(data[2]) * 256 + Int(data[3]); track.discTotal = Int(data[4]) * 256 + Int(data[5])
                }
            }
        }
        // Keep normal scanning permissive for formats the editing path refuses.
        // Some valid ID3 artwork causes AVFoundation's full metadata list to be
        // empty even though the file still contains its editable text fields.
        if metadata.isEmpty, url.pathExtension.lowercased() == "mp3",
           let recovered = try? ID3Editor.readTrackMetadata(at: url, track: track) {
            track = recovered
        }
        return track
    }

    private static func numbers(_ string: String) -> (Int, Int) {
        let parts = string.split(separator: "/", omittingEmptySubsequences: false)
        return (parts.first.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } ?? 0,
                parts.count > 1 ? Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 0 : 0)
    }
}
