// swift-tools-version:5.9
//
// Exists only so the sync code can be tested with `swift test`. The app
// itself is built from Journ.xcodeproj.
//
// The merge, store and session are compiled twice: by Xcode as part of the
// app, and here as a standalone module, JournSync. That works only as long
// as they use nothing from the files left out below.
import PackageDescription

let package = Package(
    name: "JournSync",
    platforms: [.macOS(.v14)],
    targets: [
        .target(
            name: "JournSync",
            path: "Source",
            exclude: ["JournApp.swift", "JournalWindow.swift", "JournalTextEditor.swift", "Assets.xcassets"]
        ),
        .testTarget(name: "JournSyncTests", dependencies: ["JournSync"], path: "Tests"),
    ]
)
