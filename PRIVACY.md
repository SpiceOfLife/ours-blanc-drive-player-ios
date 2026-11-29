# Privacy

Drive Player reads your Google Drive with the read-only scope (`drive.readonly`) to list and play your audio files.
Everything stays on your iPhone: the sign-in token is kept in the iOS Keychain, the library index, artwork and
downloaded songs are stored in the app's own storage. Nothing is sent anywhere except to Google's APIs.
Signing out revokes the token and clears the library.
