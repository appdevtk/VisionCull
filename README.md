# VisionCull

VisionCull is a native macOS app and Swift CLI for ranking, reviewing, and tagging photos locally. Apple Vision scores photos and proposes motifs, a category, and a short caption assembled from its recognized labels. You can shortlist photos, review their metadata, and send approved changes to XMP sidecars or Immich.

## Build and run

Requires macOS 15+ and Xcode 16+ on a Mac. The [macOS workflow](.github/workflows/macos.yml) builds the app and CLI on an Apple Silicon runner. It exercises Apple Vision and the full CLI workflow on-device, verifies that both executables contain ARM64 code, and packages them as ZIP artifacts. For a local development build:

```sh
swift test
Scripts/build-macos.sh
open dist/VisionCull.app
dist/visioncull --help
```

The build script uses `/Applications/Xcode.app` if only the Command Line Tools are selected. Set `DEVELOPER_DIR` to use another Xcode installation. For a direct `swift test` with Command Line Tools selected, run `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift test`.

The build is ad-hoc signed for development. Distribution to other Macs may require Developer ID signing and notarization.

## Review photos

1. Choose **Open → Folder** and select a directory. VisionCull scans supported images recursively. **Find Similar Photos** is an optional scan setting that adds Vision feature prints and a similar-photo strip to the review.
2. Review the images in the sidebar. Edit motifs, category, topics, moods, styles, star rating, caption, capture date, and GPS and use **Save Edits**. Existing EXIF, IPTC, XMP, and Apple Photos metadata can populate these fields. Capture dates without a timezone remain unzoned. Missing date and GPS are left blank.
3. Mark the photos you reviewed and choose **Review Marked**. Check each photo's proposed metadata, select the photos to approve, and choose **Approve Photos**. Saving another edit clears an earlier approval.
4. Choose **Export → XMP**. Export to a separate folder to keep the source folder untouched. Subfolders are preserved. **Save Review** keeps edits and approvals in a JSON file you can reopen.

The **Aesthetics** panel shows the Apple Vision score (−1 to +1), the utility-image flag when present, and color and tone estimates from a downsized sRGB preview. It includes brightness, contrast, saturation, deep shadows, near-white highlights, and a small palette. Topics group recognized subjects and scenes. Mood suggestions are based on visual cues such as low contrast or vivid color, and can be edited like any other tag. Your star rating is a separate, manual choice.

Search the sidebar by topic, mood, style, or other photo text. Multiple words can match different fields. German and English aliases work in the search, so `ruhig` also finds `Calm`. Older review JSON files still open.

Use **Sort by** in the sidebar to order the current list by Vision score, stars, capture date, file name, or import order. Reverse the direction with the arrow beside the picker. Click a photo in the inspector or choose **Enlarge** to browse the sorted list with the arrow keys and zoom in.

### Rank and export top picks

Choose **Sort by → Top Picks** to put the 40 highest-scoring visible photos first. The remaining photos stay below them. Choose **Settings** beside the list or **Tools → Top Picks** to change the number of picks, set a minimum Vision score, filter by comma-separated tags, skip utility images, or keep one photo from each group of similar shots. Ranking with similar groups generates and caches missing feature prints.

Browse the results in the large preview with the thumbnail strip or arrow keys. **Show in Photo List** puts this selection at the top of the sidebar in rank order. Use **Mark Picks** when you want to select those photos for batch editing or approval.

The **Export** menu in Top Picks offers a standalone HTML contact sheet with embedded thumbnails and a JSON report with the review, ordered selection, and similar groups. For local files and Apple Photos, you can also copy the originals and prefix each filename with its rank. Immich album reviews use cached previews. Download the originals from Immich when you need print-resolution files.

Enable **Open → Analyze Foreground Palette** before scanning to see the subject palette and frame coverage alongside the scene palette. The same option is `--subject` for `scan`, `photos`, and `immich scan`.

```sh
dist/visioncull scan ~/Pictures/Trip --review trip.json --subject
dist/visioncull select trip.json --limit 20 --min-score 0.3 --tags beach,sunset \
  --duplicates --threshold 0.92 --output ./trip-picks --rank-prefix \
  --report trip-picks.json --contact-sheet trip-picks.html
```

For optional Claude captions, mark photos and choose **Tools → Describe Marked with Claude**, or run `visioncull describe trip.json --top 20` with `ANTHROPIC_API_KEY` set. The CLI also accepts `--all`, a saved `--preset`, or exact photo paths. This action sends resized JPEG previews to Anthropic and may incur API charges. Applying a changed caption makes the photo pending approval.

### Learn and reuse tags

VisionCull keeps a local tag vocabulary. When you approve a review, it reuses recognized spellings, aliases, and clear typos. For example, a collection that already uses `Abendlicht` will keep that spelling when you enter `Golden Hour`. Unclear matches list the existing choices before approval. A term without a match can join the vocabulary when you approve it.

A new scan uses past approvals to suggest personal tags. VisionCull needs at least two different, similar photos with consistent tags before it changes a mood or style suggestion. It can also suggest your known topics and motifs for similar photos. Source metadata takes precedence. You review each suggestion and choose your own stars. This learns from approvals made with this version, including older reviews you reopen and approve again.

The vocabulary lives under `~/Library/Application Support/VisionCull` alongside the analysis cache. If you supply `--cache DIR` for a scan, use the same option for the CLI approval. Reused analysis gets fresh tag suggestions from the current vocabulary.

Existing, different XMP files are preserved. If they already exist or two inputs share a sidecar name, resolve the conflict or choose a fresh export location. The app rejects a reviewed file that changed before export. Review JSON files contain local file paths and may contain GPS.

The analysis cache is stored under `~/Library/Application Support/VisionCull`. A second scan of the same images reuses analysis for the same file revision and model settings. Metadata and sidecars are read again, even on a cache hit.

### Apple Photos and iCloud

Use **Open → Apple Photos** to read a page of recent photos available to the app in the system photo library. PhotoKit calls the required permission “read/write.” VisionCull uses it to fetch assets and copy original still-image resources to its own cache. XMP for these photos always goes to a separate export folder.

Enable **Download iCloud-only originals** to let PhotoKit fetch originals that are stored in iCloud. This can use network data and local disk space. With downloads disabled, unavailable originals appear in scan issues. Apple Photos originals copied into the local cache remain available to saved reviews until that cache is removed. Live Photo video companions and alternate RAW resources are outside this workflow.

Use the packaged app or CLI so macOS can display the Photos permission prompt. The packaged CLI supports `photos --limit N --offset N` and the optional `--icloud` flag.

### Immich

Choose an approved photo and explicitly select **Update Existing** or **Upload New**. Enter the server URL and an API key with the permissions needed for the action. The app keeps the key in memory for the current action. The CLI gets it from `IMMICH_API_KEY`.

- **Update existing:** Supply the exact Immich asset UUID. VisionCull verifies its checksum against the local original before updating metadata. If the checksum differs, verify the original in Immich before trying again.
- **Upload new:** Supply a target album UUID. VisionCull checks for an existing checksum before sending the image. A duplicate result asks you to verify the returned asset ID and then explicitly choose Update. If an upload succeeds and a later step fails, the error includes the new asset ID so you can finish with Update and the album UUID.
- VisionCull reads the server’s tag catalog before sending tags. The API key needs permission to read tags as well as to create and attach them as needed. It reuses matching tags and their IDs, including recognized German and English names. For several uncertain matches, edit the tag in the review and approve again before retrying. VisionCull adds confirmed motifs and category as Immich tags. New structured Immich tags use paths such as `Topics/Travel`, `Moods/Calm`, and `Styles/Warm tones`. Existing matching tags under `VisionCull/` can be reused. XMP keeps its existing keyword namespace. A confirmed star rating becomes the Immich rating and `xmp:Rating`. The Vision score and image measurements stay in VisionCull. To send an edited capture time to Immich, include an explicit timezone offset. The server URL must use HTTPS, with HTTP accepted on loopback for local testing.

### Review an Immich album using previews

In the app, choose **Open → Immich Album**, enter the server URL and API key, load the album list, and select **Analyze Previews**. VisionCull downloads the selected album's still-image previews and caches them locally. The original files stay on the server. Text and image analysis run on the Mac. The original capture date, GPS, caption, stars, and tags come from the Immich asset record. The reference search and comparison use the cached preview pixels.

The app shows separate photo counts for preparing previews and analyzing them locally. **Cancel Scan** stops the import. Cached previews and analysis from finished photos are available when you scan the album again.

Review, edit, and approve the results as usual. Open **Immich target details** in the send preview to see the bound asset ID. VisionCull verifies the server, original checksum, and scanned asset revision again before updating. A changed asset needs a fresh scan. Sending applies changed, supported metadata fields and attaches confirmed tags. XMP copies go to an export folder. The API key stays in memory during the app session and is never saved with the review.

The API key needs permission to read albums and assets and view their previews. Album pagination on recent Immich versions uses the metadata search endpoint. Sending requires the relevant asset and tag permissions. This path uses Immich's preview API, existing asset IDs, and the same built-in metadata endpoints as the local workflow.

```sh
dist/visioncull immich albums --server https://immich.example.com
dist/visioncull immich scan --server https://immich.example.com --album <ALBUM_UUID> --review immich-review.json
dist/visioncull preview immich-review.json
dist/visioncull approve immich-review.json --all
dist/visioncull immich batch immich-review.json --all --server https://immich.example.com
```

The last command previews the updates. Add `--apply` to send them after checking the output. With a custom `--cache DIR`, use the same directory for scan and approval. Linux can exercise the metadata workflow with `--metadata-only`.

### Saved searches, comparison, and content

- **Tools → Saved Searches** combines text, topics, moods, styles, and minimum stars. Apply a filter, mark its results, and use **Edit Marked Photos** to add, remove, or replace tags and set stars for the batch. Edits go back to Pending before they can be sent.
- **Tools → Tag Synonyms** stores your preferred spelling. The duplicate check lists close pairs in the open review or the Immich tag catalog. Choose **Use as Alias**, adjust the two names if needed, and save the rule. Applying aliases at approval normalizes the review. Immich looks for an existing tag ID when syncing.
- **Compare Photos** in the inspector opens similar photos side by side. You can also pick two photos manually. Zoom and drag are linked. The detail score is an estimate from a downsized preview, so it is most useful for comparing the same scene. Choose a favorite to store it in the review. A fresh scan adds detail values to older photos.
- **Tools → Find by Content** ranks the open review by a description or a reference photo. Text searches use Vision's recognized concepts and local language embeddings when available. Reference search uses Vision feature prints. Mark interesting results to tag them together. A first reference search caches any missing feature prints locally.

### Immich batches

After approval, choose **Preview in Immich**, or mark approved photos and choose **Tools → Preview Marked in Immich**. The preview searches by exact checksum and verifies the returned asset. Use **Immich target details** to enter an asset UUID or choose **Upload new original** and enter the album UUID. The preview shows metadata changes and tags to create or attach. Send the selected, ready photos. Changed target metadata or tag mappings require a fresh preview.

Use `visioncull immich batch REVIEW.json --preset NAME --server URL` for a CLI preview. Add `--apply` to send after the checks pass. A map file supplied via `--map FILE.json` uses the exact relative path as the key and one explicit action per value:

```json
{
  "day-1/IMG_001.jpg": { "assetID": "f7d2d3d4-2832-4ad3-8606-dfb56f1518b5" },
  "day-1/IMG_002.jpg": { "uploadAlbumID": "b627b862-c762-4387-a979-9bd5baad59eb" }
}
```

### CLI example

```sh
dist/visioncull scan ~/Pictures/Test --duplicates --review review.json
dist/visioncull preview review.json
dist/visioncull edit review.json 'day-1/IMG_001.jpg' \
  --subjects 'garden,flowers' --category Nature --description 'Flowers beside a path' \
  --topics 'Flowers & gardens' --moods 'Calm' --styles 'Soft contrast' --rating 4
dist/visioncull preview review.json --search 'garden calm'
dist/visioncull search save 'Calm garden' --topics 'Flowers & gardens' --moods Calm --stars 4
dist/visioncull search run 'Calm garden' review.json
dist/visioncull find review.json --text 'ruhiger Garten'
dist/visioncull approve review.json 'day-1/IMG_001.jpg'
dist/visioncull export review.json --output ./xmp-export
```

Use `Scripts/smoke-cli.sh "$PWD/dist/visioncull"` to run a disposable local folder through scan, cache reuse, preview, approval, and XMP export. On Linux, the smoke script uses `--metadata-only`. Apple Vision, the native UI, PhotoKit, and Immich checksumming use the macOS build.

[Project background and the original prototype benchmark](docs/case-study.md).
