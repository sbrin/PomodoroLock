# Pomodoro Lock

Pomodoro Lock is a native macOS menu bar application. It locks the screen, keyboard, and mouse during breaks.

## Requirements

- macOS 12.0 or later (Apple Silicon and Intel).
- Accessibility permission in System Settings.

## Installation

1. Download `Pomodoro-Lock.pkg` from the [Releases](https://github.com/sbrin/PomodoroLock/releases) page.
2. Open the `.pkg` file.
3. If macOS blocks the installer, open **System Settings → Privacy & Security** and click **Open Anyway**.
4. Follow the installer steps to install **Pomodoro Lock.app** into `/Applications`.
5. Open **Pomodoro Lock** from `/Applications`.
6. Enter an unlock password and an optional lock screen message in the Settings window.
7. Grant Accessibility permission when macOS prompts you.

## Usage

- **Start a session:** Click the **P** icon in the menu bar. A 25-minute work timer starts.
- **Pre-lock transition:** During the final 30 seconds of work, the screen fades smoothly into the lock screen.
- **Break lock:** When the work timer reaches zero, the screen turns black for 5 minutes. Keyboard and mouse input is blocked on all displays.
- **Unlock early:** Type your unlock password on the keyboard. No input field appears. The keyboard layout does not matter because the application reads physical key codes.
- **Stop the timer:** Click the running timer in the menu bar to return to the idle **P** icon.
- **Change settings or quit:** Right-click the menu bar icon and select **Settings…** or **Quit**.

## Build from Source

Run the build script to compile the universal binary (`arm64` + `x86_64`) and create the installer package:

```bash
./build.sh
```

The script writes the installer to `dist/Pomodoro-Lock.pkg`.

### Testing with Short Intervals

Override the default intervals in seconds with environment variables:

```bash
LOCK_WORK_SEC=10 LOCK_BREAK_SEC=15 LOCK_WARN_SEC=5 ./build/Pomodoro\ Lock.app/Contents/MacOS/PomodoroLock mypass "Take a break"
```
