# App Store listing material

`screenshots/<locale>/*.png`: the App Store screenshots (Apple Vision Pro: 3840 x 2160, no transparency), uploaded in file-name order by the
workflow **App Store listing** (Actions > App Store listing > Run workflow). The workflow only touches the version that is still being
prepared in App Store Connect (never the one on sale), and it never submits anything for review: that stays a button in App Store Connect.

- Run it with **apply** unticked first: it prints the versions, the listing's texts and the screenshots that are there, and changes nothing.
- **apply** ticked: uploads the screenshots of this folder in front of the ones already there (tick **replace** to remove the old ones), and
  sets the promotional text / marketing URL when given.
