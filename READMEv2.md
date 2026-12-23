How the Unified Table Works

Torrent Status column reflects live state:
Value	Meaning
Active	In Transmission and downloading
Paused	In Transmission but stopped
Complete	In Transmission and 100% done
Removed	No longer in Transmission (torrent was deleted)

File Status column reflects disk state:
Value	Meaning
Present	.mp4/.mkv exists in torrent_downloads
Deleted	File was deleted (via UI or externally)
Pending	Torrent active, file not yet complete
Missing	Torrent completed but file not found
Action Button Rules

    Play → shown when File State = Present

    Pause/Resume → shown when Torrent State = Active or Paused

    Delete Torrent → shown when in Transmission; removes torrent only, file stays

    Delete File → shown when File State = Present; deletes file + removes torrent (prevents re-download)

    Resubmit → shown when Torrent State = Removed OR File State = Deleted/Missing; re-adds magnet and clears flags

Non-Video File Cleanup

A background daemon thread walks /home/kumar/Downloads/torrent_downloads every 60 seconds and deletes any file whose extension is not .mp4 or .mkv — but only if its mtime is older than 5 minutes (so a file being written by a torrent won't be touched). Empty subdirectories are also removed.
Search & Pagination

    Search box filters server-side across unique_key, name, and magnet

    50 records per page, with Prev/Next and page-number buttons

    Total count shown above pagination controls
