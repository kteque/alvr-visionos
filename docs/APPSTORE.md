# App Store submission

The App Store Connect record is filled in by `Actions > App Store > Run workflow` from the files in `appstore/`
(texts, keywords, review notes, `review_video_url.txt`, screenshots in `appstore/screenshots/`, 3840x2160 PNG without alpha).
Default is a dry run (fills in, submits nothing). Tick **submit** to send the build to App Review. Version and build number
are inputs (empty build = the newest valid build of that version). Release after approval is manual.

Not possible through Apple's API, done once by hand in App Store Connect: App Privacy (Data Not Collected, then Publish),
App Motion Information, EU DSA trader status, and "automatically available in new countries" off (Pricing and Availability).
Territories left out on purpose: China, South Korea, Vietnam, Russia (`EXCLUDED` in `scripts/appstore_submit.py`).

## Changing the listing of a version that is on sale

Apple lets one field change without a new version and without a review: the **promotional text** (the lines above the description, at
most 170 characters). `appstore/promotional_text.txt` + **promo_only** ticked sets it on the version on sale and touches nothing else.

Everything else (screenshots, description, keywords, the links) belongs to a version and can only change with the **next version**: a new
build with a higher version number through the TestFlight workflow, then this workflow with that version (it opens the version, fills it
from `appstore/`, and submits when **submit** is ticked). **status_only** prints what the listing has today: the two links, the
promotional text, the screenshots' file names.

Screenshots: `appstore/screenshots/*.png`, 3840 x 2160, no transparency, shown in file-name order; a run replaces the whole set.
