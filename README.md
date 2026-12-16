# v4-hathi-indexer
The code here will contact hathitrust and download the latest updates to their materials, determine which are publically accessible, and which are not publically accessible, and will add those updates to the ingest queues for the staging or production indexes.

The top level script to be executed is updateifnewer.   It accepts the command line arguments of
-  -v  verbose   
-  -t  test (downloads files but doesn't send anything to solr input queues)
-  -a  force a check of whether the AWS environment variables are defined
-  -i  <arg>   specify which indexes are to be updated  staging  or production or staging:production
  
If there is a locally maintained cache of all records (in the full_dump directory under the data directory) the update process will merge the updates into that cache ensuring it is up to date.  At present the scripts for initially populating the cache of records is only half-ported, and resides in the bak directory.
  

## Rebuilding the record cache from scratch

`startfromscratch` rebuilds `data/full_dump` from HathiTrust's newest monthly full file (`hathi_full_YYYYMMDD.txt.gz`, found through `hathi_file_list.json`). It then merges in only the daily updates published since that file. It uploads nothing.

    startfromscratch -v          # asks before deleting an existing data directory; -f deletes it without asking
    startfromscratch -v -r 042   # resume an interrupted fetch at chunk 042

- **Locks:** it holds two locks for the whole run.
  - The cron job's local `flock` file, `v4-hathi-indexer.lock` (or `$HATHI_LOCKFILE`), so a scheduled run on the same host waits.
  - A lock shared between hosts, kept in S3 (see below), so `updateifnewer` skips its runs on any host.
- **Disk space:** it checks before the download, and again before the fetch. The fetch needs about twice the cache's size, because `merge_updates` keeps a copy in `full_dump_prev`. The estimate uses `$HATHI_BYTES_PER_RECORD` bytes per record (default 3000, against about 1,500 measured), so about 20 GB for 3.5M records.
- **Duration:** the fetch takes roughly 12 hours, at about 80 records a second.
- **Unavailable records:** record numbers that return no record are listed in `data/full_dump/missing_ids.txt`. Records lost to failed requests are fetched again.

When it finishes, do each environment in turn, staging first:

    delete_withdrawn_records -v -i staging    # delete index records that are no longer in the cache (-t to only list them)
    upload_all_records -v -i staging          # send the whole cache to the ingest bucket

Then run the same two commands with `-i production`.

**Load production in batches.** Sending all 73 chunks at once took about 1½ hours to index on staging (December 2026). During that time the Solr leader stopped committing for about 35 minutes while merges caught up, then committed about 1.4M documents at once. On production, the replicas would then download all of that while serving searches. Instead, send 15–20 chunks a night with `-c`:

    upload_all_records -v -i production -c 000-019    # night 1
    upload_all_records -v -i production -c 020-039    # night 2, and so on

`-c` takes a range, a list or both (`-c 038,055`, `-c 0-9,38`), and `-t` lists what would be sent. Each upload is checked and retried once. Any chunks that still fail are listed at the end, with the `-c` option to resend them, and the script exits with status 2. `-i` is required.

`delete_withdrawn_records` refuses to upload more deletes than `$HATHI_MAX_DELETE_PCT` percent (default 5) of the index's HathiTrust records, unless given `-f`.

## The shared S3 lock

`updateifnewer` and `startfromscratch` take a lock kept in S3, so a rebuild on one host and the scheduled update on another never run at the same time. By default it's `s3://virgo4-ingest-production-inbound/locks/v4-hathi-indexer.lock`, which can be changed with `$HATHI_S3_LOCK`. The `locks/` prefix triggers no ingest.

- **Taking it:** the lock is taken with a conditional write (`put-object --if-none-match '*'`), which only one host can win. It's released when the script exits.
- **When it's held:** `updateifnewer` skips its run and exits with status 75, and the log says who holds the lock.
- **Stale locks:** a lock older than `$HATHI_LOCK_STALE_HOURS` (default 36) is assumed to be left behind by a killed run. It's taken over with a warning.
- **Requirements:** the AWS CLI 2.22 or later, with `s3:PutObject`, `s3:GetObject` and `s3:DeleteObject` on the lock object.

To check or clear it by hand:

    hathi_lock status
    hathi_lock unlock
