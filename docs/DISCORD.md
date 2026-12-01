# Discord voice channel view

EasyVolume can show the people in your current Discord voice channel, the volume you set for each of them in Discord, and who is speaking. It only reads; nothing in Discord is changed. The view is off by default.

EasyVolume is not affiliated with, endorsed by or sponsored by Discord Inc. Discord is a trademark of Discord Inc.

## Turn it on

Because EasyVolume is open source, it can't ship a Discord client secret. You create your own free Discord application once:

1. Open EasyVolume's settings and turn on **Advanced → Show Discord voice channel**. A Discord section appears in the mixer.
2. Create an application at https://discord.com/developers/applications (New Application).
3. Under **OAuth2**, add the redirect `http://localhost` and save.
4. Copy the **Client ID** and **Client Secret** into the Discord section and click **Save & Connect**. Discord then asks you to authorize EasyVolume; click **Authorize** there.

The Discord app must be running on this Mac. EasyVolume talks to it through its local RPC socket.

### If Discord rejects the authorization ("scope" error)

Discord only grants the voice RPC scopes of an application it hasn't approved to the application's owner and its App Testers. Make sure the Discord app on this Mac is logged into the account that created the application, or add that account under **App Testers** in the Developer Portal (and accept the invite if one is sent). Then click **Connect** in EasyVolume's Discord section to start a new authorization, and click **Authorize** in Discord.

## Remove your credentials

In the Discord section, open the credentials and click **Forget**. That deletes the client secret and the tokens from your Keychain and clears the Client ID. Switching the view off alone keeps them for later. If you used Volume Mixer before, its own Keychain items are left alone; delete them in Keychain Access (service `dev.philipp.VolumeMixer.discord`) once you no longer use Volume Mixer. EasyVolume reads its Keychain items once per launch, so to delete them in Keychain Access instead of with **Forget**, quit EasyVolume first.

## What it sends where

- `discord.com` (`/api/oauth2/token`): once at authorization and whenever the access token is renewed (OAuth token exchange).
- `cdn.discordapp.com`: the avatars of the people in your channel.

The client secret and tokens are stored in your macOS Keychain (service `de.sakros.EasyVolume.discord`). Turning the view off stops all of this; turning it on again reuses the stored credentials.

## How the meters work

Discord gives macOS one mixed stream, so EasyVolume can't measure people separately. Each person's meter shows Discord's overall level while that person is speaking; if two people talk at once, both show the same level. To read that level, EasyVolume measures Discord's audio without changing it (unless you changed Discord's own row in the mixer), which needs the System Audio Recording permission. Joining a voice channel never brings up the macOS prompt on its own: macOS asks the first time you change an app's volume in EasyVolume, and the meters work once you allow it.
