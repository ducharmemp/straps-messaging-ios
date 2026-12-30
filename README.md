# Straps Messages for iOS

Straps users can read agent messages, reply to Neovim sessions and answer permission requests from an iPhone running iOS 26 or later. The app pairs with up to 16 machines through [straps-messaging](https://github.com/ducharmemp/straps-messaging).

**Unverified: the Xcode build, simulator tests, Rust exchange and phone installation still need a Mac.** Run the checks below before using the app with a working session.

## Install on an iPhone

1. On a Mac with Xcode 26 or later, open `StrapsMessagesApp.xcodeproj`. Select the `StrapsMessagesApp` scheme.
2. Add your Apple Account in Xcode settings. Under the app target’s Signing & Capabilities, select your team and leave automatic signing on. If your team cannot register `org.straps.messages`, choose a unique bundle identifier. Use an unchanged checkout for the simulator exchange below.
3. Connect the iPhone and accept the trust prompt. Enable Developer Mode under Settings > Privacy & Security if Xcode requests it. Select the phone as the run destination.
4. Choose Product > Run. Check that Straps Messages opens to Messages and that Manage machines opens the Machines screen.

Keep the same team and bundle identifier for updates. **Do not delete the app to resolve a signing error unless you can pair each machine again.**

## Pair a machine

Follow [Get started](https://github.com/ducharmemp/straps-messaging#get-started) to install the helper, set `state`, configure the HTTPS relay and enroll the approver’s passkey. Substitute the iPhone installation above for the Android installation.

**Use a code from a machine you control.** Another machine can use a familiar label.

1. On the machine, replace the example origin and label in `straps-message-client --state "$state" pair https://relay.example.org "Work laptop"` and run the command.
2. On the phone, select Manage machines > Pair with machine. Tap Scan QR code and allow camera access, or enter the relay origin and code. Check the origin and tap Continue.
3. Check the relay origin and machine label. Tap Import with more than 30 seconds left. If time runs out, cancel and start a new pairing.
4. Type the phone’s six digits at the machine’s prompt. Enter the machine’s next six digits on the phone within three minutes and tap Confirm.
5. Tap Approve on relay. The app copies the approval check value and opens the relay page. Paste the value before copying anything else, or type the value from Machines. Compare the pair ID with the machine’s output before approving with your passkey. If the relay returns `401`, check the approval from Machines.
6. In Neovim with the messaging extension, run `:MessengerDraft Hello from Neovim`. Run `:MessengerSend` in the draft and select Send. Tap Refresh inbox on the phone and reply to the message. Run `:MessengerReceive` in Neovim and check the reply.

If the helper saved a pair but the phone did not confirm it, follow [Pair with a code](https://github.com/ducharmemp/straps-messaging#pair-with-a-code) to discard the incomplete pair before starting again.

For a [manual pair](https://github.com/ducharmemp/straps-messaging/blob/main/relay/README.md#provision-a-pair-manually), transfer the new `app` object as a file over a private channel that authenticates the sender. Choose Import pairing document. Compare the origin and pair ID through the same channel before tapping Import. Check the exchange in step 6.

## Answer requests and retry messages

The standalone extension defaults to `session_sync = false`. Use `require('straps_messenger').setup({ session_sync = true })` to receive session requests. straps-suite enables session sync by default. Anyone with access to the paired app can read secrets in permission reviews and grant the permissions you can grant in Neovim. To check the setting, ask a session to offer two choices through `ask_user`. Select one on the phone and check the answer in Neovim.
Open a conversation and tap Review and answer. Check the machine, task and request before selecting a choice or sending a text answer. **Approval can let the editor run commands or change files on the machine.** Open Subagents in the parent conversation to review a child’s requests.

Each machine can have one pending submission. If a send leaves a message Pending, restore connectivity or finish relay approval. Tap Retry saved submission in the conversation or in Machines. The app sends the same message ID and encrypted bytes. Check for Submitted before sending another message to the machine. Submitted means the relay accepted the message. Check Neovim for receipt.

## Background checks and alerts

While active, the app waits five seconds between checks. Tap Refresh inbox to check sooner. In Machines, Background refresh starts on. The app requests a background check no sooner than 15 minutes later. **iOS decides when to run the check and may leave messages on the relay until you open the app.** The app has no continuous background session or Apple Push Notification service (APNs) connection.

Turn on Notifications in Machines and grant permission in iOS. Send a test message while the app is in the background. After a background check, look for a local “New message” alert without message text. Tap the alert to open the conversation. If no alert arrives, open Messages and check the inbox. Notification permission does not control refresh.

## Remove a machine or reset the phone’s data

The app encrypts its local state with a device key in the Keychain and excludes its state directory from backups. In Machines, Remove deletes the pair, history, drafts and pending submission from the phone. The relay keeps its routes.

If the app reports Cannot open messages, unlock the phone and tap Try again. If the data remains unreadable and you accept losing all pairs, messages and pending submissions, choose Reset local data > Delete. Check that Machines lists no pairs.

**After either endpoint loses or restores its state, pair again with fresh keys.** The [protocol](https://github.com/ducharmemp/straps-messaging/blob/main/PROTOCOL.md) requires a saved count of encryption reservations for each key. Discard the old pair at both ends. Never import its old document, even after a reinstall. Repeat the message exchange for each new pair.

## Check the package on x86_64 Linux

Enable `nix-command` and `flakes` in Nix. Run the commands from the repository root:

```sh
nix develop -c swift test
nix develop -c swiftc -frontend -parse -target arm64-apple-ios26.0 App/*.swift Sources/StrapsMessages/*.swift Tests/StrapsMessagesTests/*.swift AppTests/*.swift
```

Check the Swift test report for failures and the parser exit status for zero. **Linux cannot type-check the iOS app or run the Apple framework tests.** The parser checks syntax.

## Check the app on a Mac

Select Xcode 26 or later for command-line builds. Install the iOS 26 simulator runtime and create an iPhone 17 simulator. From the repository root, run:

```sh
xcodebuild -project StrapsMessagesApp.xcodeproj -scheme StrapsMessagesApp \
  -destination 'platform=iOS Simulator,name=iPhone 17,OS=latest' test
```

Look for `TEST SUCCEEDED`. The regular simulator run skips `LiveInteropTests`. Use a phone to check camera access, passkey approval, background refresh and notification taps.

## Check the exchange with Rust on a Mac

Install Rust with Cargo, Python 3, `pkg-config` and OpenSSL 3.5 or later. Make its headers and libraries available to Cargo through `pkg-config`. Put the protocol checkout with `rust/Cargo.toml` and `rust/Cargo.lock` at `../straps-message-protocol` or set `STRAPS_PROTOCOL_DIR` to its absolute path. Keep the app bundle identifier `org.straps.messages` so the script can find the simulator’s app directory.

```sh
bash scripts/interop.sh
```

The script builds `straps-message-client`, creates an iPhone 17 simulator named `StrapsInterop` and adds a temporary root certificate to that simulator. It runs a Python HTTPS relay on the Mac’s loopback interface. On exit the script attempts to delete the simulator and temporary files.

Look for `Swift and Rust paired, exchanged messages and acknowledged both queues. Swift read the Rust roster.` **The exchange uses a test relay and bypasses the phone interface.** Repeat the pairing procedure against your relay to check browser approval and delivery through Neovim.
