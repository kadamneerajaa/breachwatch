#!/bin/zsh
# Run ONE marked step of sql/08_synthetic.sql (the header lines + the "-- @@STEP n" block),
# time it, append its output to a log, and exit non-zero if the step errored.
#
# usage (from anywhere):  scripts/run_step.sh <step_no> <logfile>
# run all steps, stopping at the first failure:
#   for n in 1 2 3 4 5 6 7 8; do scripts/run_step.sh $n run.log || break; done
SQL=${0:A:h}/../sql/08_synthetic.sql
step=$1; log=$2
work=$(mktemp -d)
tmp=$work/step_$step.sql; out=$work/step_$step.out
awk '/^-- @@STEP /{exit} {print}' $SQL > $tmp
awk -v s="-- @@STEP $step:" 'index($0,s)==1{on=1} on && /^-- @@STEP / && index($0,s)!=1{exit} on{print}' $SQL >> $tmp
title=$(grep -m1 "^-- @@STEP $step:" $SQL | sed 's/^-- @@//')
[ -z "$title" ] && { echo "no step $step in $SQL"; exit 2; }
t0=$(date +%s)
snow sql -f $tmp > $out 2>&1; rc=$?
t1=$(date +%s)
if [ $rc -ne 0 ] || grep -q "╭─ Error" $out; then st=FAILED; else st=OK; fi
{ echo "=================================================================="
  echo "$title"
  echo "status: $st   elapsed: $((t1-t0)) s   finished: $(date '+%Y-%m-%d %H:%M:%S')"
  echo "=================================================================="
  cat $out; echo; } >> $log
echo "$title | $st | $((t1-t0)) s"
[ $st = OK ] || { echo "output kept in $out"; exit 1; }
rm -rf $work
