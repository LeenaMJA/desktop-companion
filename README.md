# Desktop Companion

A nameable desktop companion for macOS 14 or later. It supports Claude and OpenAI chat, on-device voice dictation, spoken replies, Obsidian and local text edits, and reviewed actions in supported Mac apps.

## Build from source

Install Apple's Command Line Tools for Xcode and run `./build.sh` from the repository root.

The script builds an ad-hoc signed universal app for Apple silicon and Intel. Open the resulting `Desktop Companion.app` and follow [START-HERE.txt](START-HERE.txt). A [Claude Code setup prompt](Claude-Setup-Prompt.txt) is included.

## Data and permissions

API keys go into macOS Keychain on the Mac where the app is installed. File access is scoped to folders the user selects. App controls use macOS Accessibility. When the user enables a capability for a message, the selected provider can receive the file contents or visible app control labels needed for that request. The app asks for approval before saving a file or acting on a control.
