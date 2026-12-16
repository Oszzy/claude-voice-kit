# Claude Voice

Hands-free Claude Code for your Mac. Click the menu bar icon, talk, and replies appear under the notch. Say "off" to stop.

## Needs
- Apple silicon Mac, macOS 14 or later, Xcode command line tools (`xcode-select --install`)
- Claude Code at `~/.local/bin/claude`, signed in
- whisper.cpp: `brew install whisper-cpp`
- The speech model:

      mkdir -p ~/models/whisper
      curl -L -o ~/models/whisper/ggml-small.en.bin https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-small.en.bin

## Install

    ./make-cert.sh   # once, so permissions survive rebuilds
    ./build.sh

Allow Microphone, Accessibility, Screen Recording and (optional) Camera when asked.

## Good to know
- Speech is transcribed on your Mac. What you say, screen details and camera photos (if the camera is on) go to Claude.
- Claude can control your Mac and run commands. It is told to ask before sending, buying or deleting, but watch what it does.
