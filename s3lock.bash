#
# A lock shared between hosts, held as an object in S3. Sourced by updateifnewer, startfromscratch
# and hathi_lock, so a rebuild on one host (startfromscratch) and the scheduled update on another
# (updateifnewer under cron) never work at the same time.
#
# The lock is taken with a conditional write (put-object --if-none-match '*'): S3 creates the object
# only if the key doesn't exist, so exactly one host wins. It is released on exit. A lock older than
# HATHI_LOCK_STALE_HOURS is treated as left behind by a run that was killed, and is taken over with
# a warning. hathi_lock shows or removes the lock by hand.
#
# Settings (environment):
#    HATHI_S3_LOCK            lock object (default s3://virgo4-ingest-production-inbound/locks/v4-hathi-indexer.lock;
#                             the locks/ prefix triggers no ingest notifications)
#    HATHI_LOCK_STALE_HOURS   age after which a lock is considered abandoned (default 36)
#    HATHI_S3_LOCK_HELD       set by the process holding the lock, so scripts it runs don't try again
#    (HATHI_S3_LOCK=none turns the S3 lock off.)
#
# Needs an AWS CLI that supports put-object --if-none-match (version 2.22 or later, or a version 1
# release from late 2024 on) with s3:PutObject, s3:GetObject and s3:DeleteObject on the lock object.
#
# Uses Echo and Verbose from outputfuncs.bash.

HATHI_S3_LOCK=${HATHI_S3_LOCK:-s3://virgo4-ingest-production-inbound/locks/v4-hathi-indexer.lock}
HATHI_LOCK_STALE_HOURS=${HATHI_LOCK_STALE_HOURS:-36}

s3lock_bucket=`echo $HATHI_S3_LOCK | sed -e 's#^s3://\([^/]*\)/.*#\1#'`
s3lock_key=`echo $HATHI_S3_LOCK | sed -e 's#^s3://[^/]*/##'`
s3lock_owned=0
s3lock_token=

# print the lock's contents (empty if there is no lock)
function s3lock_read ()
{
    aws s3 cp "$HATHI_S3_LOCK" - 2> /dev/null
}

# try once to create the lock object; returns 0 if taken, 1 if someone else holds it, 2 on any other
# error, 3 if this AWS CLI is too old for --if-none-match. (Trying is more reliable than asking
# "aws ... help": in a minimal container the help pages can't be rendered and come back empty.)
function s3lock_try ()
{
    local body=`mktemp`
    local err=`mktemp`
    s3lock_token="`hostname`:$$:`date +%s`:$RANDOM$RANDOM"
    {
        echo "token=$s3lock_token"
        echo "host=`hostname`"
        echo "pid=$$"
        echo "script=$1"
        echo "started=`date +%s`"
        echo "started_at=`date -u '+%Y-%m-%dT%H:%M:%SZ'`"
    } > $body
    aws s3api put-object --bucket "$s3lock_bucket" --key "$s3lock_key" --if-none-match '*' \
        --body $body > /dev/null 2> $err
    local status=$?
    local message=`cat $err`
    rm -f $body $err
    if [[ $status == 0 ]] ; then
        return 0
    fi
    if [[ "$message" =~ PreconditionFailed|412|ConditionalRequestConflict|409 ]] ; then
        return 1
    fi
    if [[ "$message" =~ Unknown\ options.*if-none-match ]] ; then
        Echo "Warning: this AWS CLI (`aws --version 2>&1 | head -1`) doesn't support put-object --if-none-match;"
        Echo "         the shared S3 lock needs AWS CLI 2.22+ (or a version 1 release from late 2024 on)"
        return 3
    fi
    Echo "Error: unable to write the lock $HATHI_S3_LOCK: $message"
    return 2
}

# take the lock for this process and release it on exit
# returns 0 if taken (or already held by a parent process), 1 if held elsewhere, 2 on error,
# 3 if the S3 lock can't be used here (turned off, or the AWS CLI is too old)
function s3lock_acquire ()
{
    local script=$1
    if [[ "$HATHI_S3_LOCK_HELD" == "1" ]] ; then
        Verbose "S3 lock already held by the calling process"
        return 0
    fi
    if [[ "$HATHI_S3_LOCK" == "none" ]] ; then
        Echo "Warning: the shared S3 lock is turned off (HATHI_S3_LOCK=none)"
        return 3
    fi

    s3lock_try "$script"
    local status=$?
    if [[ $status == 1 ]] ; then
        local holder=`s3lock_read`
        local started=`echo "$holder" | sed -n -e 's/^started=//p'`
        local age_hours=-1
        if [[ "$started" =~ ^[0-9]+$ ]] ; then
            age_hours=$(( (`date +%s` - started) / 3600 ))
        fi
        if (( age_hours >= HATHI_LOCK_STALE_HOURS )) ; then
            Echo "Warning: taking over a lock $age_hours hours old, which is assumed to be abandoned:"
            echo "$holder" | sed -e 's/^/       /' | log
            aws s3 rm "$HATHI_S3_LOCK" > /dev/null 2>&1
            s3lock_try "$script"
            status=$?
        else
            Echo "Lock $HATHI_S3_LOCK is held by another run:"
            echo "$holder" | egrep '^(host|pid|script|started_at)=' | sed -e 's/^/       /' | log
            return 1
        fi
    fi
    if [[ $status != 0 ]] ; then
        return $status
    fi

    s3lock_owned=1
    export HATHI_S3_LOCK_HELD=1
    trap s3lock_release EXIT
    Verbose "Took the lock $HATHI_S3_LOCK"
    return 0
}

# release the lock, but only if this process took it and it is still ours
function s3lock_release ()
{
    if [[ "$s3lock_owned" != "1" ]] ; then
        return 0
    fi
    s3lock_owned=0
    local holder=`s3lock_read`
    if [[ "$holder" == *"token=$s3lock_token"* ]] ; then
        aws s3 rm "$HATHI_S3_LOCK" > /dev/null 2>&1 && Verbose "Released the lock $HATHI_S3_LOCK"
    else
        Echo "Warning: the lock $HATHI_S3_LOCK is no longer ours, leaving it in place"
    fi
}
