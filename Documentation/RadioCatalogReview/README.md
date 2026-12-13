# Radio catalog follow-up, October 27, 2026

This review follows the snapshot included in Mac version 1.4.2, build
202610270643. These changes require a subsequent build. They do not change the
build already submitted to Apple.

The starting catalog had 41,821 channels and 44,726 stream records. The reviewed
catalog has 41,764 channel identities, of which 41,743 have an eligible stream.
All 44,726 stream IDs and station UUIDs remain available for favorite migration.

## Results

- Reviewed all 45 exact shared-stream groups. No stream URL is shared by distinct
  eligible channels after the changes.
- Merged 57 additional duplicate records. This includes bitrate-labelled KFJC
  and StreamingSoundtracks copies found during playlist checks, and three
  Breakz endpoints whose simultaneous 256 KiB samples were byte-identical.
- Repaired Rockland Ludwigshafen and Omroep Tilburg links. Removed the incorrectly
  attached Peppermint alternate from ffn 80er without merging those two stations.
- Withheld 33 stream records, leaving 21 station identities temporarily unavailable.
  These include obsolete themed feeds that resolve to other channels, an Oasis
  feed identifying as KCHS 101.9, unverified regional mappings, and a TuneIn
  announcement presented as Ukulele Island. They remain recorded with reasons.
- Checked all 22 default URLs containing `.pls`. Each returned audio, rather than
  a playlist. Fourteen now use checked direct endpoints or omit unnecessary query
  suffixes. Eight retain their working audio URLs. Live response bitrate and codec
  metadata were corrected where available. A filename suffix alone is not a
  reliable playlist test.
- Assigned 258 previously missing country codes using broadcaster-owned websites
  with verifiable location or transmission-area evidence. Another seven unknown
  identities disappear through confirmed merges. There are 744 country codes
  still unknown. Hosting platforms, server locations, language and country-code
  domain suffixes alone were not used to guess a station's country.

## Decisions and evidence

[Shared-stream decisions](shared-stream-decisions.csv) records each original
conflict, its resolution and a source link. [Stream checks](stream-checks.json)
records bounded HTTP audio and playlist probes, response metadata and short byte
prefixes. Full audio and scraped pages are not included.

[Playlist decisions](playlist-decisions.csv) records all 22 checked URLs and any
replacement. [Stream repairs](stream-repairs.csv) records the two wrong-station
links replaced. [Withheld streams](withheld-streams.csv) records each excluded
stream and reason. [Aliases](new-channel-aliases.csv) records every merge.
[Breakz comparison](breakz-comparison.json) records hashes and matching windows.

[Country additions](country-additions.csv) records assignments against the starting
identities, including identities subsequently merged. Sources include broadcaster
legal addresses in Berlin, Halle, Dresden, Stuttgart, Bad Vilbel and Belgrade,
and explicitly identified German transmission areas. Generic directory and
stream-host domains were excluded. Existing incorrect country labels on duplicate
records are superseded by their retained, verified station identity.

## Playback and saved stations

Schema version 2 adds `stream_exclusions`, with a reason and source URL per stream,
and `country_sources` for surviving country assignments. A station without an
eligible stream does not appear in browsing or country counts. Excluded streams
cannot become defaults, alternates or bitrate-filter matches. Defaults prefer the
highest listed bitrate among eligible streams; only live checks establish actual
current bitrate.

Old channel aliases are flattened to their surviving identity. Withheld favorites
stay saved and appear in the existing unavailable-stations section. They can be
removed by the user, or return automatically when a future catalog restores a
verified stream for the same identity. No favorite is silently redirected to a
known wrong station merely to eliminate a shared URL.

## Classical filter review, December 13, 2026

The initial review removed five of 309 entries from Classical. Three had
incorrect feeds and returned after verification, leaving 307 stations.
Klassik Radio Healing and Klassik Xmas remain in general search only.

| Listing | Evidence from the selected feed |
| --- | --- |
| Klassik Radio Healing | The stream identifies as Healing Spirits and played Snatam Kaur. The [station listing](https://radiojox.com/station/klassik-radio-healing/) describes ambient and new age programming. |
| Klassik Xmas | Despite the seasonal description, the [last ten songs](https://api.laut.fm/station/klassik-xmas/last_songs) included David Guetta, Ozzy Osbourne and Kim Wilde. The live feed also reported Aerosmith and YUNGBLUD. |
| WFCR 88.5 | The stream reported 88.5 NEPM and News. The [NEPM player](https://www.nepm.org/schedules) uses WFCR-HD.mp3 for Classical NEPM and WFCR.mp3 for the main feed. |
| Wisconsin Public Radio, 24 Hour Classical | The selected wpr-ideas-mp3-64 feed identified itself as WPR News Network. |
| WSCL 89.5 FM Classical Delmarva | The selected endpoint is WESMFM. The [broadcaster's player](https://www.delmarvapublicmedia.org/programming-notes) assigns that stream to jazz, blues and NPR news, with WSCLFM for classical. |

Recheck these entries when the streams or programming change. Mixed services
with documented classical programming remain eligible. A generic Talk tag
alone is insufficient to exclude a station.

### Restored music feeds

The [verified replacements](classical-streams.csv) played for more than
15 seconds each in AVFoundation. The MP3 bitrates below were measured
from the streams.

- Classical NEPM uses WFCR-HD at 320 kbps.
- WSCL Classical Delmarva uses the broadcaster’s WSCLFM redirect at
  56 kbps. Its ICY genre says Talk, but its stream name is WSCL-FM and
  the broadcaster maps this URL to Classical Delmarva.
- [WPR Music](https://www.wpr.org/new/wpr-music) identifies as WPR Music
  Network at 128 kbps. Its schedule also includes jazz, world and folk
  programs, so the listing no longer promises 24-hour classical music.

Two older listings for WSCL and WPR Music now resolve through channel
aliases. Old names remain searchable. All 44,726 stream identities remain
available for favorite migration. Neither the WESM nor the WPR News feed
is eligible as an alternate for these stations.

### Playback and quality review of all 307 listings

The [playback review](classical-playback.csv) records one row per original
listing. The final Classical category contains **288 stations**. Each selected
URL passed a muted AVFoundation playback check of at least five seconds.
These are startup samples from one connection, not uptime guarantees.

We tested the URL the Mac app selects, including its preference for HTTPS.
298 initial checks passed. After longer retries, Radio Classique, Pure Mozart
and Rai Radio Classica played. The Rai HLS timeline started at a nonzero
offset, so we measured elapsed playback separately. Onic passed the short
check but repeatedly stopped near six seconds in longer tests.

- Seven URLs changed. KMFA moved to its [current player feed](https://www.kmfa.org/player/?playerID=3805).
  Discover Classical, WRR and WUOL moved to higher bitrate stereo streams.
  WXXI moved from 64 kbps MP3 to HE-AAC. Radio Classique and Pure Mozart
  now use verified HTTPS links.
- Five duplicate listings became aliases. The expired New Classical FM
  session link resolves to CFMZ. Two Colorado listings, Maine and ICI
  Musique Classique resolve to better existing feeds. Old station UUIDs
  still resolve for favorite migration.
- Fourteen entries remain outside Classical but searchable. Four had only
  56 or 64 kbps MP3 feeds (WSCL, KDAQ-HD2, WKMS and Classical Radio
  International). Seven had repeated playback or access failures (CJSQ,
  MadMix, EBS, Hotmix, Onic, Australian Digital Radio Network Classical
  and Only Mozart). Three Classical California streams (Americana and both
  Nuestra Música editions) advanced in AVFoundation but produced repeated
  AAC decoding errors in independent samples. Recheck these before restoring.
- KPBS Classical's selected AAC feed measured about 128 kbps despite its
  56 kbps catalog entry and 256 kbps name. We corrected the label and rate.

The CSV's probe columns describe the original feed and may be empty when
the decoder could not measure it. The playback duration is the longest
successful sample of the final URL, including the destination for aliases.
The original URL is represented by its SHA-256 digest to avoid publishing
temporary session parameters. Recheck changed endpoints before applying
old decisions. HE-AAC stereo feeds were evaluated separately from MP3.
