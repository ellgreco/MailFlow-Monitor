// Run with Node.js only for development tests; production needs no Node runtime.
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const {dnsSnapshotState,enableDnsPanel,failureHistory,failurePage,enableDashboardTabs,rollingWindow,rollingTransport,rollingTransportHistory,rollingDailyPeaks,rollingMetric,rollingMetrics,tenantQueueReading,tenantQueueHistory,tenantQueueTrend,traceInterval,transportIntervals,intervalDailyPeaks,intervalMetric,intervalMetrics,tenantHour,tenantHours,tenantDailyPeaks,hourlyMetric,tenantMetrics,timestampMillis,localClock,formatTraceRange,shiftDay,scheduleState,historyFor,summarize,categories,keys,coreKeys,observationMax,traceSampleAverage}=require('../lib/status-script.js');
const settings={StartTime:'07:00',EndTime:'20:00',IntervalMinutes:10,MaxRunSeconds:540};
const at=s=>new Date(s);
const state=(now,start,finish)=>scheduleState(at(now),start,finish,settings,900);
const yesterday='2026-12-03T19:00:00Z',yesterdayFinish='2026-12-03T19:00:16Z';
assert.equal(localClock(at('2026-12-04T06:00:00Z')).minute,420);
assert.equal(localClock(at('2026-07-04T05:00:00Z')).minute,420);
assert.equal(localClock(at('2026-10-25T01:30:00Z')).minute,150);
assert.equal(localClock(at('2026-03-29T01:30:00Z')).minute,210);
assert.equal(shiftDay('2026-03-29',-1),'2026-03-28');
assert.equal(state('2026-12-04T05:59:00Z',yesterday,yesterdayFinish).state,'paused');
assert.equal(state('2026-12-04T06:02:00Z',yesterday,yesterdayFinish).state,'waiting');
assert.equal(state('2026-12-04T06:10:00Z',yesterday,yesterdayFinish).state,'stale');
assert.equal(state('2026-12-04T06:10:00Z','2026-12-04T06:00:00Z','2026-12-04T06:00:16Z').state,'active');
assert.equal(state('2026-12-04T19:02:00Z','2026-12-04T19:00:00Z','2026-12-04T19:00:16Z').state,'paused');
assert.equal(state('2026-12-04T19:04:00Z','2026-12-04T18:50:00Z','2026-12-04T18:50:16Z').state,'active');
assert.equal(state('2026-12-04T19:10:00Z',yesterday,yesterdayFinish).state,'paused');
assert.match(state('2026-12-04T20:43:00Z',yesterday,yesterdayFinish).message,/tomorrow 07:00/);
function run(start, overrides={}, extra={}) {
  const checks=Object.fromEntries(coreKeys.map(k=>[k,{Status:'Passed',DurationSeconds:1}]));
  for(const [k,s] of Object.entries(overrides))checks[k]={Status:s,DurationSeconds:s==='Passed'?1:null};
  return {StartedUtc:start,FinishedUtc:new Date(Date.parse(start)+15000).toISOString(),Status:Object.keys(overrides).length?'Degraded':'Operational',EndToEndStatus:Object.keys(overrides).length?'Degraded':'Operational',ServiceStatus:Object.keys(overrides).length?'Degraded':'Operational',RunState:'Completed',Checks:checks,DeliverySeconds:2,GraphVisibleSeconds:3,ImapVisibleSeconds:4,...extra};
}
const a=run('2026-12-04T06:00:00Z');
const b=run('2026-12-04T06:10:00Z',{IMAPMail:'Timeout',GraphMail:'Skipped',CalendarDelete:'Failed'},{DeliverySeconds:999,GraphVisibleSeconds:999,ImapVisibleSeconds:999});
const abort=run('2026-12-04T06:30:00Z',Object.fromEntries(coreKeys.map(k=>[k,'Skipped'])),{Status:'Failed',EndToEndStatus:null,ServiceStatus:null,RunState:'TimedOut'});
const older=run('2026-11-04T22:59:59Z');
const future=run('2026-12-05T06:00:00Z');
const data={Runs:[a,b,abort,older,future]};
const result=historyFor(data,30,at('2026-12-04T06:40:00Z'),settings);
assert.equal(result.runs,3);
assert.equal(result.all.pass,23);
assert.equal(result.all.fail,2);
assert.equal(result.all.executed,25);
assert.equal(result.all.skip,14);
assert.equal(result.all.failureRate,8);
assert.equal(result.interrupted,1);
assert.deepEqual(result.endToEndRuns, {assessed:2, nonOperational:1});
assert.deepEqual(result.serviceRuns, {assessed:2, nonOperational:1});
assert.equal(result.categories.delivery.avg,2);
assert.equal(result.categories.graph.avg,3);
assert.equal(result.categories.imap.avg,4);
assert.equal(result.categories.calendar.avg,3);
assert.equal(result.categories.cleanup.avg,1);
assert.equal(result.categories.imap.failureRate,25);
// A known earlier run establishes coverage before the selected period.
assert.equal(result.expected,29*79+4);
const firstDay=historyFor({Runs:[a,b,abort]},30,at('2026-12-04T06:40:00Z'),settings);
assert.equal(firstDay.expected,4);
assert.equal(firstDay.observed,3);
assert.equal(firstDay.missing,1);
assert.equal(result.daily[0].all.failureRate,null);
assert.equal(historyFor({Runs:[]},30,at('2026-12-04T20:43:00Z'),settings).all.failureRate,null);
assert.equal(summarize([a,b],keys).executed,25);
assert.equal(categories.length,9);
const traced={...a,Checks:{...a.Checks,TraceQuery:{Status:'Passed',DurationSeconds:2},TransportDetails:{Status:'Passed',DurationSeconds:2},QuarantineQuery:{Status:'Passed',DurationSeconds:1}},Transport:{Pending:2,Stuck:1,TransportSamples:2,TransportSecondsSum:10},Quarantine:{Quarantined:1}};
const later={...traced,StartedUtc:'2026-12-04T06:10:00Z',FinishedUtc:'2026-12-04T06:10:15Z',Transport:{...traced.Transport,Pending:3,TransportSamples:1,TransportSecondsSum:7}};
const tr=historyFor({Runs:[traced,later]},30,at('2026-12-04T06:40:00Z'),{...settings,TraceEnabled:true});
assert.equal(tr.daily.at(-1).observations.pending,3); // overlapping snapshots, not 5
assert.equal(tr.daily.at(-1).observations.quarantine,1);
assert.equal(tr.traceSample.avg,17/3);
assert.equal(tr.groups.length,4);
assert.equal(observationMax([a],{source:'Transport',field:'Pending'}),null);
assert.equal(traceSampleAverage([a]).avg,null);

// Zero is a reported count. Missing data and a failed trace query are not counts.
const noTrace = {...traced, Checks: {...traced.Checks, TraceQuery: {Status:'Failed'}},
  Transport: {Pending:99}, Quarantine: {Quarantined:0}};
const gap = historyFor({Runs:[noTrace]}, 7, at('2026-12-04T06:40:00Z'), settings);
assert.equal(gap.daily.length, 7);
assert.equal(gap.daily.at(-1).observations.pending, null);
assert.equal(gap.daily.at(-1).observations.quarantine, 0);
assert.deepEqual(gap.endToEndRuns, {assessed:1, nonOperational:0});
assert.deepEqual(gap.serviceRuns, {assessed:1, nonOperational:0});
assert.equal(gap.all.fail, 1); // The failed trace query still counts in check statistics.
assert.equal(gap.groups.at(-2).fail, 1);
assert.equal(gap.groups.at(-1).pass, 1);
assert.equal(gap.groups.at(-1).executed, 1);

// Recollections can update a trace disposition in the same closed hourly window.
const hour = 3600000;
const firstHour = Date.parse('2026-12-03T22:00:00Z');
const asOf = firstHour + 4 * hour;
function snapshot(start, collected, counts) {
  return {Scope:'Tenant', Complete:true, WindowStartUtc:new Date(start).toISOString(),
    WindowEndUtc:new Date(start + hour).toISOString(), CollectedUtc:new Date(collected).toISOString(), ...counts};
}
const early = snapshot(firstHour, firstHour + hour, {Total:100, Failed:5, Pending:1});
const revision = {...early, CollectedUtc:new Date(firstHour + hour + 60000).toISOString(), Failed:2};
const nextHour = snapshot(firstHour + hour, firstHour + 2 * hour, {Total:50, Failed:2, Pending:0});
const q0 = snapshot(firstHour, firstHour + hour, {Total:100, Quarantined:0});
const q1 = snapshot(firstHour + hour, firstHour + 2 * hour, {Total:50, Quarantined:3});
const attempted = {...nextHour, Complete:false, Failed:600};
const observed = tenantHours([
  {Transport:revision}, {Transport:early, Quarantine:q0}, {Transport:nextHour, Quarantine:q1},
  {Transport:attempted}, {Transport:{Total:100,Failed:99}}, {Transport:{...early, Scope:'Probe'}},
  {Transport:{...early, WindowEndUtc:new Date(asOf + hour).toISOString()}},
], asOf);
assert.equal(observed.Transport.size,2);
assert.equal(observed.Transport.get(firstHour).snapshot.Failed,2);
assert.equal(observed.Quarantine.size,2);
assert.equal(tenantHour({...early, Complete:false}, asOf),null);
assert.equal(tenantHour({...early, WindowStartUtc:'invalid'}, asOf),null);
const rates = hourlyMetric(tenantMetrics.Transport[0], nextHour, firstHour + hour, observed.Transport);
assert.equal(rates.value,4);
assert.equal(rates.delta,2); // Percentage points, 4% minus 2%.
assert.deepEqual(rates.trend.slice(-3),[null,2,4]);
const quarantine = hourlyMetric(tenantMetrics.Quarantine[0], q1, firstHour + hour, observed.Quarantine);
assert.equal(quarantine.delta,3); // A measured zero provides a valid comparison.
const blankRate = hourlyMetric(tenantMetrics.Transport[0], {...nextHour, Total:0,Failed:0}, firstHour + hour, observed.Transport);
assert.equal(blankRate.value,null);
assert.equal(blankRate.delta,null);
const gapTrend = hourlyMetric(tenantMetrics.Quarantine[0], q1, firstHour + 3*hour, observed.Quarantine);
assert.equal(gapTrend.delta,null); // Never substitute a nonconsecutive observation.
assert.deepEqual(gapTrend.trend.slice(-4),[0,3,undefined,3]);
const peaks = tenantDailyPeaks(observed);
assert.equal(peaks.get('2026-12-03').failed,2);
assert.equal(peaks.get('2026-12-04').quarantine,3); // 23 UTC reporting hour belongs to the next Stockholm date.
assert.equal(peaks.get('2026-12-04').pending,0);
const absent = tenantHours([{Transport:{...nextHour, Complete:false},Quarantine:q1}], asOf);
assert.equal(absent.Transport.size,0);
assert.equal(tenantDailyPeaks(absent).get('2026-12-04').pending,undefined);
assert.equal(tenantDailyPeaks(absent).get('2026-12-04').quarantine,3);
assert.equal(observationMax([{...traced, Transport:nextHour}],{source:'Transport',field:'Pending'}),null);
// The new transport cohort uses the exact adjacent poll boundaries. Hourly
// quarantine, 4.3 transport and historical probe measurements remain distinct.
const pollEnd = Date.parse('2026-12-04T09:40:02Z'), tenMinutes = 600000;
const pollAsOf = pollEnd + tenMinutes * 6;
function poll(start, end, fields={}) {
  return {Scope:'Tenant',Complete:true,WindowKind:'SinceLastRun',BaselineKind:'PreviousSuccess',
    WindowStartUtc:new Date(start).toISOString(),WindowEndUtc:new Date(end).toISOString(),
    CollectedUtc:new Date(end+5000).toISOString(),Total:50,PendingMessages:1,Pending:2,Failed:2,Stuck:1,PreviousPendingAssessed:true,PreviouslyPendingMessages:1,PreviouslyPendingRecipients:2,ObservedPendingMessages:1,...fields};
}
const firstPoll = poll(pollEnd - 2*tenMinutes, pollEnd - tenMinutes, {BaselineKind:'FirstRun',PendingMessages:0,PreviousPendingAssessed:false,PreviouslyPendingMessages:0});
const nextPoll = poll(pollEnd - tenMinutes, pollEnd, {PendingMessages:2,ObservedPendingMessages:2});
const doublePoll = poll(pollEnd, pollEnd + 2*tenMinutes, {PendingMessages:15,Total:100,Failed:5,PreviouslyPendingMessages:0,PreviouslyPendingRecipients:0});
const afterGap = poll(pollEnd + 3*tenMinutes, pollEnd + 4*tenMinutes);
const inputs = [{Transport:nextPoll,Quarantine:q1},{Transport:early},{Transport:doublePoll},
  {Transport:afterGap},{Transport:firstPoll},{Transport:{...nextPoll,Complete:false}},
  {Transport:{...doublePoll,Failed:11},Checks:{TraceQuery:{Status:'Failed'}}},
  {Transport:{...nextPoll,CollectedUtc:new Date(pollEnd + 1000).toISOString(),PendingMessages:99}}];
const intervals = transportIntervals(inputs,pollAsOf);
assert.equal(intervals.size,4);
assert.equal(intervals.get(pollEnd).snapshot.PendingMessages,2);
assert.equal(intervals.get(pollEnd+2*tenMinutes).snapshot.Failed,5);
assert.equal(tenantHours(inputs,pollAsOf).Quarantine.size,1);
assert.equal(tenantHours(inputs,pollAsOf).Transport.size,1);
assert.equal(tenantHour(poll(firstHour,firstHour+hour),asOf),null); // Even an exactly hourly poll interval is separate.
assert.equal(traceInterval(early,pollAsOf),null);
for(const fields of [{Complete:false},{WindowEndUtc:nextPoll.WindowStartUtc},{BaselineKind:'unknown'},
  {WindowStartUtc:'bad'},{CollectedUtc:nextPoll.WindowStartUtc}]) {
  assert.equal(traceInterval({...nextPoll,...fields},pollAsOf),null);
}
const [newMetric,carryMetric,failureMetric] = intervalMetrics;
const latestReading = intervalMetric(newMetric, intervals.get(pollEnd), intervals, 10);
assert.equal(latestReading.value,2); // Unique pending messages and pending recipient deliveries are distinct.
assert.equal(latestReading.delta,2);
assert.deepEqual(latestReading.trend,[0,2]);
// One earlier trace with two recipients remains pending at the next poll, then resolves.
assert.equal(carryMetric.read(firstPoll),null);
assert.equal(intervalMetric(carryMetric,intervals.get(pollEnd),intervals,10).value,1);
assert.equal(nextPoll.PreviouslyPendingRecipients,2);
assert.equal(intervalMetric(carryMetric,intervals.get(pollEnd),intervals,10).delta,null);
assert.equal(intervalMetric(carryMetric,intervals.get(pollEnd+2*tenMinutes),intervals,10).value,0);
assert.equal(intervalMetric(carryMetric,intervals.get(pollEnd+2*tenMinutes),intervals,10).delta,-1);
const catchupReading = intervalMetric(newMetric,intervals.get(pollEnd+2*tenMinutes),intervals,10);
assert.equal(catchupReading.delta,null); // Raw counts over 20 and 10 minutes have no displayed delta.
assert.match(catchupReading.changeHint,/ifferent interval lengths/);
assert.equal(catchupReading.trend.at(-2),null); // Sparkline distinguishes a missed run from zero.
assert.equal(intervalMetric(failureMetric,intervals.get(pollEnd+2*tenMinutes),intervals,10).delta,1);
assert.equal(intervalMetric(newMetric,intervals.get(pollEnd+4*tenMinutes),intervals,10).delta,null);
const resetEntry = traceInterval({...nextPoll,BaselineKind:'CoverageReset',PreviousPendingAssessed:true},pollAsOf);
assert.equal(intervalMetric(newMetric,resetEntry,intervals,10).delta,null);
assert.equal(intervalMetric(carryMetric,resetEntry,intervals,10).value,1);
assert.equal(intervalMetric(carryMetric,resetEntry,intervals,10).delta,null); // Fresh recheck, discontinuous receipt coverage.
const empty = traceInterval({...nextPoll,Total:0,PendingMessages:0,Failed:0},pollAsOf);
assert.equal(intervalMetric(newMetric,empty,intervals,10).value,0);
assert.equal(intervalMetric(failureMetric,empty,intervals,10).value,null);
const intervalPeaks = intervalDailyPeaks(intervals);
assert.equal(intervalPeaks.get('2026-12-04').pending,15);
assert.equal(intervalPeaks.get('2026-12-04').previousPending,1);
const firstOnly = transportIntervals([{Transport:firstPoll}],pollAsOf);
assert.equal(intervalDailyPeaks(firstOnly).get('2026-12-04').previousPending,undefined);
assert.equal(intervalDailyPeaks(firstOnly).get('2026-12-04').stuck,undefined);
assert.equal(intervalPeaks.get('2026-12-04').quarantine,undefined);
const crossed = poll(Date.parse('2026-12-04T22:55Z'),Date.parse('2026-12-04T23:05Z'));
const midnight = transportIntervals([{Transport:crossed}],Date.parse('2026-12-05T00:00Z'));
assert.equal(intervalDailyPeaks(midnight).get('2026-12-05').pending,1);
// The tenant total comes from its own complete 90-date scan, even when the incremental worker failed.
function queue(end, count, recipients) {
  const date = new Date(end);
  date.setUTCHours(0,0,0,0);
  date.setUTCDate(date.getUTCDate()-89);
  return {Complete:true,WindowStartUtc:date.toISOString(),WindowEndUtc:new Date(end).toISOString(),
    CollectedUtc:new Date(end+4000).toISOString(),PendingMessages:count,PendingRecipients:recipients};
}
const queueZero = queue(pollEnd-tenMinutes,0,0), queueOk = queue(pollEnd,14,18);
const readQueue = tenantQueueReading(queueOk,pollAsOf);
assert.equal(readQueue.count,14);
assert.equal(tenantQueueReading(queueZero,pollAsOf).count,0);
for (const q of [undefined, {...queueOk,Complete:false}, {...queueOk,PendingRecipients:3}, {...queueOk,WindowStartUtc:nextPoll.WindowStartUtc}]) {
  assert.equal(tenantQueueReading(q,pollAsOf),null);
}
const queueRuns = [
  run(queueZero.WindowEndUtc,{TenantQueueQuery:'Passed'},{TenantQueue:queueZero}),
  run(nextPoll.WindowEndUtc,{TraceQuery:'Failed',TenantQueueQuery:'Passed'},{TenantQueue:queueOk}),
  run(doublePoll.WindowEndUtc,{TenantQueueQuery:'Failed',TraceQuery:'Passed'},{TenantQueue:{...queueOk,PendingMessages:99},Transport:doublePoll}),
];
const queueSummary=historyFor({Runs:queueRuns},7,new Date(pollAsOf),settings);
assert.equal(queueSummary.queues.get(pollEnd).count,14);
assert.equal(queueSummary.queues.get(pollEnd+2*tenMinutes),null);
assert.equal(queueSummary.intervals.size,1);
assert.equal(queueSummary.daily.at(-1).intervalPeaks.tenantPending,14);
assert.equal(queueSummary.daily.at(-1).intervalPeaks.pending,15);
// During an upgrade all three sources can overlap on one day. Identically named
// series keep the counts and grouping of their own source, including real zeroes.
const mixedDay = historyFor({Runs:[...queueRuns, later,
  run('2026-12-04T07:00:00Z', {TraceQuery:'Passed',QuarantineQuery:'Passed'}, {Transport:nextHour,Quarantine:q1})
]}, 7, new Date(pollAsOf), settings).daily.at(-1);
assert.deepEqual([mixedDay.intervalPeaks.pending, mixedDay.tenantPeaks.pending, mixedDay.observations.pending], [15, 0, 3]);
assert.deepEqual([mixedDay.intervalPeaks.quarantine, mixedDay.tenantPeaks.quarantine, mixedDay.observations.quarantine], [undefined, 3, 1]);
assert.equal(queueSummary.groups.at(-2).fail,2);
assert.equal(tenantQueueTrend(readQueue,queueSummary.queues,10).delta,14);
assert.deepEqual(tenantQueueTrend(readQueue,new Map(),10).trend,[14]);
const afterFailed = tenantQueueReading(queue(pollEnd+3*tenMinutes,15,18),pollAsOf);
assert.equal(tenantQueueTrend(afterFailed,queueSummary.queues,10).delta,null);
assert.equal(tenantQueueTrend(afterFailed,queueSummary.queues,10).trend.at(-2),null);
// Current snapshots use fixed rolling scopes. Overlap is never additive and a
// historical full scan cannot supply the prior value of a 60-minute queue delta.
function rolling(end, fields={}) {
  return {Scope:'Tenant',Complete:true,WindowKind:'Rolling',LookbackMinutes:15,
    WindowStartUtc:new Date(end-15*60000).toISOString(),WindowEndUtc:new Date(end).toISOString(),
    CollectedUtc:new Date(end+4000).toISOString(),Total:100,Pending:5,PendingMessages:3,Failed:2,Delivered:93,...fields};
}
function rollingQueue(end, fields={}) {
  return {Complete:true,WindowKind:'Rolling',LookbackMinutes:60,
    WindowStartUtc:new Date(end-hour).toISOString(),WindowEndUtc:new Date(end).toISOString(),
    CollectedUtc:new Date(end+4000).toISOString(),PendingMessages:2,PendingRecipients:3,Stuck:1,StuckAfterMinutes:30,
    OldestPendingSeconds:1800,AveragePendingSeconds:900,...fields};
}
const rollA = rolling(pollEnd-tenMinutes), rollB = rolling(pollEnd,{Pending:6,PendingMessages:4,Failed:4,Delivered:90});
const rollEmpty = rolling(pollEnd+tenMinutes,{Total:0,Pending:0,PendingMessages:0,Failed:0,Delivered:0});
assert.ok(rollingTransport(rollA,pollAsOf));
assert.equal(traceInterval(rollA,pollAsOf),null);
assert.equal(tenantHour(rollA,pollAsOf),null);
assert.equal(rollingTransport(nextPoll,pollAsOf),null);
assert.equal(rollingTransport(nextHour,pollAsOf),null);
for (const fields of [{Complete:false},{Complete:'true'},{Scope:'tenant'},{LookbackMinutes:'15'}, {LookbackMinutes:16},
  {WindowStartUtc:new Date(pollEnd-15*60000-1000).toISOString()}, {WindowEndUtc:new Date(pollEnd+1000).toISOString()},
  {WindowStartUtc:'2026-12-04T09:25:02.0000001Z',WindowEndUtc:'2026-12-04T09:40:02.0000001Z'},
  {CollectedUtc:new Date(pollEnd-1).toISOString()},{CollectedUtc:new Date(pollAsOf+60001).toISOString()},
  {Total:99},{PendingMessages:7},{PendingMessages:0},{Failed:'4'},{Pending:6.5},{Delivered:NaN}]) {
  assert.equal(rollingTransport({...rollB,...fields},pollAsOf),null,JSON.stringify(fields));
}
assert.ok(rollingWindow({...rollB,CollectedUtc:new Date(pollAsOf+60000).toISOString()},pollAsOf,15));
const rollingRuns = [
  run(rollA.WindowEndUtc,{TraceQuery:'Passed'},{Transport:rollA}),
  run(rollB.WindowEndUtc,{TraceQuery:'Passed'},{Transport:rollB}),
  run(rollEmpty.WindowEndUtc,{TraceQuery:'Passed'},{Transport:rollEmpty}),
  run(new Date(pollEnd+2*tenMinutes).toISOString(),{TraceQuery:'Failed'},{Transport:rolling(pollEnd+2*tenMinutes)}),
];
const rollingHistory = rollingTransportHistory(rollingRuns,pollAsOf);
const pendingRolling = rollingMetric(rollingMetrics[0],rollingHistory.get(pollEnd),rollingHistory,10);
assert.equal(pendingRolling.value,4);
assert.equal(pendingRolling.delta,1);
assert.deepEqual(pendingRolling.trend,[3,4]);
assert.equal(rollingDailyPeaks(rollingHistory).get('2026-12-04').pending,4); // 3 and 4 overlap, never 7.
assert.equal(rollingMetric(rollingMetrics[1],rollingHistory.get(pollEnd),rollingHistory,10).delta,2);
assert.equal(rollingMetric(rollingMetrics[0],rollingHistory.get(pollEnd+tenMinutes),rollingHistory,10).value,0);
assert.equal(rollingMetric(rollingMetrics[1],rollingHistory.get(pollEnd+tenMinutes),rollingHistory,10).value,null);
assert.equal(rollingHistory.get(pollEnd+2*tenMinutes),null);
const afterRollFailure = rollingTransport(rolling(pollEnd+3*tenMinutes),pollAsOf);
assert.equal(rollingMetric(rollingMetrics[0],afterRollFailure,rollingHistory,10).delta,null);
assert.equal(rollingMetric(rollingMetrics[0],afterRollFailure,rollingHistory,10).trend.at(-2),null);
const legacyBeforeRolling = rollingTransportHistory([
  run(rollA.WindowEndUtc,{TraceQuery:'Passed'},{Transport:poll(pollEnd-2*tenMinutes,pollEnd-tenMinutes)}),
  rollingRuns[1]
],pollAsOf);
assert.equal(rollingMetric(rollingMetrics[0],legacyBeforeRolling.get(pollEnd),legacyBeforeRolling,10).delta,null);
assert.deepEqual(rollingMetric(rollingMetrics[0],legacyBeforeRolling.get(pollEnd),legacyBeforeRolling,10).trend,[null,4]);
const queueA = rollingQueue(pollEnd-tenMinutes), queueB = rollingQueue(pollEnd,{
  PendingMessages:1,PendingRecipients:2,Stuck:0,OldestPendingSeconds:600,AveragePendingSeconds:300
});
const queueEmpty = rollingQueue(pollEnd+tenMinutes,{
  PendingMessages:0,PendingRecipients:0,Stuck:0,OldestPendingSeconds:null,AveragePendingSeconds:null
});
const queueReading = tenantQueueReading(queueB,pollAsOf);
assert.equal(queueReading.scope,'Rolling:60');
assert.equal(queueReading.average,300);
assert.equal(tenantQueueReading(queueEmpty,pollAsOf).count,0);
assert.equal(tenantQueueReading(queueEmpty,pollAsOf).average,null);
assert.equal(tenantQueueReading(rollingQueue(pollEnd,{Stuck:0,OldestPendingSeconds:0,AveragePendingSeconds:0}),pollAsOf).average,0);
assert.equal(tenantQueueReading({...queueB,OldestPendingSeconds:3604,AveragePendingSeconds:3604},pollAsOf).oldest,3604);
for (const fields of [{Complete:false},{WindowKind:'Unknown'},{LookbackMinutes:'60'},{LookbackMinutes:59},
  {WindowStartUtc:new Date(pollEnd-hour+1000).toISOString()}, {PendingMessages:3}, {PendingMessages:0},
  {WindowStartUtc:'2026-12-04T08:40:02.0000001Z',WindowEndUtc:'2026-12-04T09:40:02.0000001Z'},
  {PendingRecipients:'2'},{Stuck:3},{Stuck:-1},{StuckAfterMinutes:0},{AveragePendingSeconds:601},
  {OldestPendingSeconds:3604.01},{OldestPendingSeconds:null},{AveragePendingSeconds:NaN},{AveragePendingSeconds:'0'}]) {
  assert.equal(tenantQueueReading({...queueB,...fields},pollAsOf),null,JSON.stringify(fields));
}
assert.equal(tenantQueueReading({...queueEmpty,AveragePendingSeconds:0},pollAsOf),null);
const queueNow = tenantQueueHistory([
  run(queueA.WindowEndUtc,{TenantQueueQuery:'Passed'},{TenantQueue:queueA}),
  run(queueB.WindowEndUtc,{TenantQueueQuery:'Passed',TraceQuery:'Failed'},{TenantQueue:queueB}),
  run(queueEmpty.WindowEndUtc,{TenantQueueQuery:'Passed'},{TenantQueue:queueEmpty}),
],pollAsOf);
assert.equal(tenantQueueTrend(queueReading,queueNow,10).delta,-1);
assert.equal(tenantQueueTrend(queueReading,queueNow,10,'oldest').delta,-1200);
assert.deepEqual(tenantQueueTrend(queueReading,queueNow,10,'average').trend,[900,300]);
assert.equal(tenantQueueTrend(tenantQueueReading(queueEmpty,pollAsOf),queueNow,10,'average').delta,null);
assert.equal(tenantQueueTrend(tenantQueueReading(queueEmpty,pollAsOf),queueNow,10,'average').trend.at(-1),null);
const fullBeforeRolling = tenantQueueHistory([
  run(queueA.WindowEndUtc,{TenantQueueQuery:'Passed'},{TenantQueue:queue(pollEnd-tenMinutes,2,3)})
],pollAsOf);
assert.equal(tenantQueueTrend(queueReading,fullBeforeRolling,10).delta,null);
assert.deepEqual(tenantQueueTrend(queueReading,fullBeforeRolling,10).trend,[null,1]);
assert.equal(tenantQueueTrend(readQueue,queueNow,10).delta,null); // Also protect a downgrade to historical scope.
const currentSummary=historyFor({Runs:[...rollingRuns,
  run(queueA.WindowEndUtc,{TenantQueueQuery:'Passed'},{TenantQueue:queueA}),
  run(queueB.WindowEndUtc,{TenantQueueQuery:'Passed'},{TenantQueue:queueB}),
  run(queueEmpty.WindowEndUtc,{TenantQueueQuery:'Passed'},{TenantQueue:queueEmpty}),
  run(new Date(pollEnd-2*tenMinutes).toISOString(),{TenantQueueQuery:'Passed'},{TenantQueue:queue(pollEnd-2*tenMinutes,14,18)})
]},7,new Date(pollAsOf),settings);
const currentDay=currentSummary.daily.at(-1);
assert.equal(currentDay.rollingPeaks.pending,4);
assert.equal(currentDay.rollingPeaks.tenantPending,2); // Max of overlapping queue snapshots, not their sum.
assert.equal(currentDay.intervalPeaks.tenantPending,14); // Historical full-scan counts remain separately readable.
assert.equal(currentDay.queueAgePeaks.oldest,1800);
assert.equal(currentDay.queueAgePeaks.average,900);
assert.equal(historyFor({Runs:[run(queueEmpty.WindowEndUtc,{TenantQueueQuery:'Passed'},{TenantQueue:queueEmpty})]},
  7,new Date(pollAsOf),settings).daily.at(-1).queueAgePeaks.average,undefined);
const midnightEnd=Date.parse('2027-01-01T00:00:00Z');
assert.ok(tenantQueueReading(rollingQueue(midnightEnd),midnightEnd+60000));
assert.ok(rollingTransport(rolling(midnightEnd),midnightEnd+60000));
// Time zones apply to grouping, freshness, and coverage, including skipped/repeated wall slots at DST.
const ny = {...settings,TimeZone:'America/New_York'};
const nyFormatter = new Intl.DateTimeFormat('en-GB',{timeZone:ny.TimeZone,hour:'2-digit',minute:'2-digit',hourCycle:'h23',timeZoneName:'shortOffset'});
const repeatedRange = formatTraceRange(nyFormatter, at('2026-11-01T05:30Z'), at('2026-11-01T06:30Z'));
assert.equal(repeatedRange,nyFormatter.format(at('2026-11-01T05:30Z')) + ' – ' + nyFormatter.format(at('2026-11-01T06:30Z')));
assert.equal(localClock(at('2026-03-08T06:59Z'),ny.TimeZone).minute,119);
assert.equal(localClock(at('2026-03-08T07:00Z'),ny.TimeZone).minute,180);
assert.equal(localClock(at('2026-11-01T05:30Z'),ny.TimeZone).minute,90);
assert.equal(localClock(at('2026-11-01T06:30Z'),ny.TimeZone).minute,90);
assert.equal(scheduleState(at('2026-12-04T11:57Z'),null,null,ny,900).state,'paused');
assert.equal(scheduleState(at('2026-12-04T12:02Z'),null,null,ny,900).state,'waiting');
const dayEdge = run('2026-12-04T01:00:00Z',{},{
  Transport:poll(Date.parse('2026-12-04T00:50Z'),Date.parse('2026-12-04T01:00Z')),
  Quarantine:snapshot(Date.parse('2026-12-03T23:00Z'),Date.parse('2026-12-04T00:09Z'),{Total:10,Quarantined:1})});
const nyHistory = historyFor({Runs:[dayEdge]},7,at('2026-12-04T14:00Z'),ny);
assert.equal(nyHistory.daily.at(-2).runs,1);
assert.equal(nyHistory.daily.at(-2).intervalPeaks.pending,1);
assert.equal(nyHistory.daily.at(-2).tenantPeaks.quarantine,1);
assert.equal(historyFor({Runs:[dayEdge]},7,at('2026-12-04T14:00Z'),settings).daily.at(-1).runs,1);
const dstSettings={...ny,StartTime:'01:00',EndTime:'03:00',IntervalMinutes:60};
const spring = ['2026-03-08T06:00Z','2026-03-08T07:00Z'].map(s=>run(s));
const fall = ['2026-11-01T05:00Z','2026-11-01T06:00Z','2026-11-01T07:00Z','2026-11-01T08:00Z'].map(s=>run(s));
const sr=historyFor({Runs:spring},1,at('2026-03-08T08:00Z'),dstSettings);
assert.equal(sr.expected,2); assert.equal(sr.observed,2);
const fr=historyFor({Runs:fall},1,at('2026-11-01T09:00Z'),dstSettings);
assert.equal(fr.expected,3); assert.equal(fr.observed,3); // One scheduled slot per local clock reading.
// Stored status before v4.2.4 covered a different set of checks.
const legacy = {...a, Status:'Degraded'};
delete legacy.EndToEndStatus;
delete legacy.ServiceStatus;
const split = historyFor({Runs:[legacy, {...a,ServiceStatus:'Degraded'}]}, 7, at('2026-12-04T06:40:00Z'), settings);
assert.deepEqual(split.endToEndRuns, {assessed:1, nonOperational:0});
assert.deepEqual(split.serviceRuns, {assessed:1, nonOperational:1});
assert.equal(split.all.pass,26);

// Use the published snapshot to verify Windows/.NET timestamps and sparse history.
assert.equal(timestampMillis('2026-12-04T06:00:00.1234567+00:00'), Date.parse('2026-12-04T06:00:00.123Z'));
assert.ok(Number.isNaN(timestampMillis(null)));
const generated = at('2026-12-04T17:00:00Z');
const mixed = historyFor({Runs:[older, a, null, {...b, Checks:[]}, future]}, 7, generated, settings);
assert.equal(mixed.runs, 1);
assert.equal(mixed.validRuns, 2);
assert.equal(mixed.invalidRuns, 3);
const earlierOnly = historyFor({Runs:[older]}, 7, generated, settings);
assert.equal(earlierOnly.runs, 0);
assert.equal(earlierOnly.validRuns, 1);
assert.equal(earlierOnly.invalidRuns, 0);

// Every failed/timed-out/mismatched test appears once, including legacy and transport runs.
const oldFailure = run('2026-11-03T23:59:50Z', {QuarantineDisposition:'Failed'});
const multiFailure = run('2026-12-04T06:15:00Z', {
  GraphMail:'Timeout', TraceQuery:'Mismatch', MailCleanup:'Skipped', TenantQueueQuery:'Failed'
});
multiFailure.Checks.GraphMail.CheckedUtc = '2026-12-04T06:15:09.9999999Z';
multiFailure.Checks.GraphMail.Message = 'private error';
multiFailure.Checks.TraceQuery.CheckedUtc = '2026-12-04T06:15:02Z';
multiFailure.Checks.TenantQueueQuery.CheckedUtc = 'invalid';
multiFailure.Checks['private-test-key'] = {Status:'Failed'};
const log = failureHistory([oldFailure, a, multiFailure, abort, null, future], generated);
assert.equal(log.validRuns, 4);
assert.deepEqual(log.entries, [
  {key:'TenantQueueQuery', time:Date.parse(multiFailure.FinishedUtc)},
  {key:'GraphMail', time:Date.parse('2026-12-04T06:15:09.999Z')},
  {key:'TraceQuery', time:Date.parse('2026-12-04T06:15:02Z')},
  {key:'QuarantineDisposition', time:Date.parse(oldFailure.FinishedUtc)}
]);
const autumn = [
  run('2026-10-25T00:58:00Z', {SMTP:'Failed'}),
  run('2026-10-25T01:01:00Z', {GraphMail:'Timeout'})
];
const repeatedHour = failureHistory(autumn, generated).entries;
assert.deepEqual(repeatedHour.map(e => e.key), ['GraphMail','SMTP']);
assert.deepEqual(repeatedHour.map(e => localClock(new Date(e.time),'Europe/Stockholm').time), ['02:01:15','02:58:15']);
assert.deepEqual(repeatedHour.map(e => localClock(new Date(e.time),'Asia/Tokyo').time), ['10:01:15','09:58:15']);
assert.equal(localClock(new Date(log.entries.at(-1).time),'America/New_York').key, '2026-11-03');
assert.deepEqual(failureHistory([abort, a], generated).entries, []);
const paged = Array.from({length:51}, (_,i) => i);
assert.deepEqual(failurePage(paged, -2), {page:1,pages:3,entries:paged.slice(0,25)});
assert.deepEqual(failurePage(paged, 2), {page:2,pages:3,entries:paged.slice(25,50)});
assert.deepEqual(failurePage(paged, 4), {page:3,pages:3,entries:[50]});
assert.equal(failurePage(paged.slice(0,50), 3).page, 2);

// DNS health has its own freshness clock and never enters mail history or failures.
const dnsSnapshot = {
  Enabled:true, Status:'Operational', CheckedUtc:'2026-12-04T06:00:00Z', FinishedUtc:'2026-12-04T06:00:10Z', ExpiresUtc:'2026-12-04T06:15:00Z',
  Domains:[{Domain:'example.org', Status:'Operational'}]
};
assert.equal(dnsSnapshotState({Enabled:false}, generated).status, 'Disabled');
assert.equal(dnsSnapshotState({Enabled:true}, generated).status, 'Unknown');
assert.equal(dnsSnapshotState(dnsSnapshot, at('2026-12-04T06:14:59.999Z')).state, 'current');
assert.equal(dnsSnapshotState(dnsSnapshot, at('2026-12-04T06:15:00Z')).state, 'stale');
assert.equal(dnsSnapshotState({...dnsSnapshot, ExpiresUtc:'2026-12-04T07:15:00+01:00'}, at('2026-12-04T06:15:00Z')).state, 'stale');
for (const override of [
  {ExpiresUtc:null}, {ExpiresUtc:'invalid'}, {ExpiresUtc:'2026-12-04T05:59:59Z'},
  {FinishedUtc:'2026-12-04T05:59:59Z'}, {CheckedUtc:'2026-12-05T06:00:00Z'}, {Domains:[]}
]) assert.equal(dnsSnapshotState({...dnsSnapshot, ...override}, at('2026-12-04T06:10:00Z')).status, 'Unknown');
const eveningDns = {...dnsSnapshot, CheckedUtc:'2026-12-04T20:40:00Z', FinishedUtc:'2026-12-04T20:40:10Z', ExpiresUtc:'2026-12-04T20:55:00Z'};
assert.equal(state('2026-12-04T20:43:00Z',yesterday,yesterdayFinish).state, 'paused');
assert.equal(dnsSnapshotState(eveningDns, at('2026-12-04T20:43:00Z')).state, 'current');
const dnsFailure = {...a, Dns:{...dnsSnapshot, Status:'Unknown', Domains:[{Domain:'example.org', Checks:{MX:{Status:'Timeout'}}}]}};
assert.deepEqual(historyFor({Runs:[dnsFailure]}, 7, generated, settings), historyFor({Runs:[a]}, 7, generated, settings));
assert.deepEqual(failureHistory([dnsFailure], generated), failureHistory([a], generated));
assert.ok(keys.every(key => !/^Dns|^(?:MX|SPF|DMARC)$/.test(key)));

function dnsPanelFixture(blockStorage = false, snapshot = dnsSnapshot) {
  const storage = new Map([['mailflow-dns-group:/status.html:example.org','1'], ['mailflow-group:/status.html:LocalSMTP','0']]);
  const button = () => Object.assign(new EventTarget(), {hidden:true});
  const status = {}, freshness = {}, actions = button(), expand = button(), collapse = button();
  const outside = {open:false, textContent:'Operational', className:'pill group-status operational'};
  const groups = snapshot.Enabled ? ['example.org','example.net'].map((domain, index) => {
    const badge = {};
    return Object.assign(new EventTarget(), {
      dataset:{dnsGroup:domain, dnsStatus:index ? 'Unknown' : 'Operational'}, open:false, badge,
      querySelector: selector => { assert.equal(selector, ':scope > summary [data-dns-badge]'); return badge; }
    });
  }) : [];
  const nodes = {'#dns-status':status, '#dns-freshness':freshness, '#dns-group-actions':actions, '#dns-expand-all':expand, '#dns-collapse-all':collapse};
  const panel = {
    querySelectorAll: selector => { assert.equal(selector, 'details[data-dns-group]'); return groups; },
    querySelector: selector => nodes[selector]
  };
  const win = {location:{pathname:'/status.html'}, sessionStorage:{getItem:key=>storage.get(key) ?? null, setItem:(key,value)=>storage.set(key,value)}};
  if (blockStorage) Object.defineProperty(win, 'sessionStorage', {get:()=>{throw new Error('Storage unavailable');}});
  let now = at('2026-12-04T06:10:00Z');
  const refresh = enableDnsPanel(panel, snapshot, win, () => now);
  return {groups,status,freshness,actions,expand,collapse,outside,storage,refresh,expire:()=>{now=at('2026-12-04T06:15:00Z');refresh();}};
}
const dnsPanel = dnsPanelFixture();
assert.equal(dnsPanel.groups[0].open, true);
assert.equal(dnsPanel.groups[1].open, false);
assert.equal(dnsPanel.actions.hidden, false);
dnsPanel.expand.dispatchEvent(new Event('click'));
assert.ok(dnsPanel.groups.every(group => group.open));
dnsPanel.collapse.dispatchEvent(new Event('click'));
assert.ok(dnsPanel.groups.every(group => !group.open));
dnsPanel.groups[0].dispatchEvent(new Event('toggle'));
assert.equal(dnsPanel.storage.get('mailflow-dns-group:/status.html:example.org'), '0');
assert.equal(dnsPanel.storage.get('mailflow-group:/status.html:LocalSMTP'), '0');
dnsPanel.expire();
assert.equal(dnsPanel.status.textContent, 'Unknown / stale');
assert.ok(dnsPanel.groups.every(group => group.badge.textContent === 'Unknown / stale'));
assert.deepEqual(dnsPanel.outside, {open:false, textContent:'Operational', className:'pill group-status operational'});
const noStorage = dnsPanelFixture(true);
noStorage.expand.dispatchEvent(new Event('click'));
assert.ok(noStorage.groups.every(group => group.open));
const disabledDns = dnsPanelFixture(false, {Enabled:false});
assert.equal(disabledDns.actions.hidden, true);
assert.equal(disabledDns.status.textContent, 'Disabled');
assert.equal(disabledDns.freshness.textContent, 'DNS monitoring is disabled.');

const tabNames = ['Monitoring history', 'Service checks', 'Tenant mail flow', 'Failed tests', 'DNS checks'];
const panelIds = ['monitoring-history', 'service-checks', 'tenant-mail-flow', 'failed-tests', 'dns-monitoring'];

function tabFixture(hash = '') {
  // Use real EventTargets to exercise the production handlers without a browser dependency.
  const elements = new Map();
  let focused;
  function element(id) {
    const attributes = new Map();
    const target = Object.assign(new EventTarget(), {
      id,
      setAttribute: (name, value) => attributes.set(name, value),
      getAttribute: name => attributes.get(name),
      contains: descendant => descendant === target,
      focus: () => { focused = id; }
    });
    elements.set(id, target);
    return target;
  }
  const panels = panelIds.map(element);
  const helpReturn = element('help-return');
  element('test-help');
  const tabs = panels.map(panel => {
    const tab = element('tab-' + panel.id);
    tab.setAttribute('aria-controls', panel.id);
    return tab;
  });
  const tablist = {hidden:true, querySelectorAll: () => tabs};
  const win = Object.assign(new EventTarget(), {location:{hash}});
  win.history = {replaceState: (_state, _title, url) => { win.location.hash = url; }};
  enableDashboardTabs(tablist, {getElementById: id => elements.get(id)}, win, () => {});
  function key(index, name) {
    const event = Object.assign(new Event('keydown', {cancelable:true}), {key:name});
    tabs[index].dispatchEvent(event);
    return event.defaultPrevented;
  }
  function check(index) {
    assert.equal(tablist.hidden, false);
    panels.forEach((panel, i) => {
      assert.equal(panel.getAttribute('role'), 'tabpanel');
      assert.equal(panel.getAttribute('aria-labelledby'), tabs[i].id);
      assert.equal(panel.hidden, i !== index);
      assert.equal(tabs[i].getAttribute('aria-selected'), String(i === index));
      assert.equal(tabs[i].tabIndex, i === index ? 0 : -1);
    });
  }
  return {tabs, win, key, check, helpReturn, focused: () => focused};
}

const fixture = tabFixture();
fixture.check(0);
fixture.tabs[1].dispatchEvent(new Event('click'));
fixture.check(1);
assert.equal(fixture.win.location.hash, '#service-checks');
tabFixture(fixture.win.location.hash).check(1); // Reload from the selected tab URL.
for (const [index, key, expected] of [[1,'End',4],[4,'ArrowRight',0],[0,'ArrowLeft',4],[4,'Home',0]]) {
  assert.ok(fixture.key(index, key));
  fixture.check(expected);
  assert.equal(fixture.focused(), fixture.tabs[expected].id);
}
assert.equal(fixture.key(0, 'Tab'), false);
fixture.win.location.hash = '#tenant-mail-flow';
fixture.win.dispatchEvent(new Event('hashchange'));
fixture.check(2);
fixture.win.location.hash = '#test-help';
fixture.win.dispatchEvent(new Event('hashchange'));
fixture.check(2);
assert.equal(fixture.helpReturn.getAttribute('href'), '#tenant-mail-flow');
assert.equal(tabFixture('#test-help').helpReturn.getAttribute('href'), '#monitoring-history');
tabFixture('#failed-tests').check(3);
tabFixture('#dns-monitoring').check(4);
const dnsTab = tabFixture('#dns-monitoring');
dnsTab.win.location.hash = '#test-help';
dnsTab.win.dispatchEvent(new Event('hashchange'));
dnsTab.check(4);
assert.equal(dnsTab.helpReturn.getAttribute('href'), '#dns-monitoring');
tabFixture('#unknown').check(0);

const chartHeadings = ['Service group performance','Average response time','Failed tests','Rolling transport and queue','Pending queue age','Hourly quarantine and transport'];
for (const file of ['lib/status-template.html','example-status.html']) {
  const html = fs.readFileSync(path.join(__dirname, '..', file), 'utf8');
  const snapshot = html.match(/<script type="application\/json" id="dashboard-history">([\s\S]*?)<\/script>/);
  assert.ok(snapshot, `${file}: include a local history payload`);
  const dns = html.match(/<script type="application\/json" id="dns-latest">([\s\S]*?)<\/script>/);
  assert.ok(dns, `${file}: include an independent DNS snapshot`);
  if (file === 'example-status.html') {
    const data = JSON.parse(snapshot[1]);
    assert.equal(data.SchemaVersion, 1);
    assert.ok(data.Enabled && data.Runs.length);
    const date = new Date(timestampMillis(data.GeneratedUtc));
    assert.ok(Number.isFinite(+date));
    assert.ok(historyFor(data, 30, date, settings).runs > 0);
    assert.equal(typeof JSON.parse(dns[1]).Enabled, 'boolean');
  } else {
    assert.equal(snapshot[1], '{{HISTORY_JSON}}');
    assert.equal(dns[1], '{{DNS_LATEST_JSON}}');
  }
  const main = html.match(/<main\b[^>]*>([\s\S]*?)<\/main>/i)[1];
  assert.match(main, /<a\b[^>]*href="#test-help"[^>]*>Help<\/a>/);
  const guide = main.match(/<article\b[^>]*id="test-help"[^>]*>([\s\S]*?)<\/article>/)[1];
  const definitions = Array.from(guide.matchAll(/<dt data-check="(\w+)">([^<]+)<\/dt><dd>([^<]+)<\/dd>/g));
  assert.deepEqual(definitions.map(match => match[1]).sort(), [...keys].sort(), file + ': every check explained once');
  const helpKeys = new Set([...Array.from(guide.matchAll(/id="help-([^"]+)"/g), match => match[1]), ...keys.map(key => 'check-' + key)]);
  for (const match of main.matchAll(/data-help="([^"]+)"/g)) {
    for (const key of match[1].split(/\s+/)) assert.ok(helpKeys.has(key), file + ': missing tooltip source ' + key);
  }
  for (const key of ['end-to-end','services','last-completed','last-success','monitoring','dns-mx','dns-spf','dns-dmarc','dns-freshness','dns-records', ...categories.slice(1,6).map(item => item.help)]) {
    assert.ok(helpKeys.has(key), file + ': missing dashboard explanation ' + key);
  }

  assert.match(guide, /id="help-return" href="#monitoring-history"/);
  const sections = Array.from(main.matchAll(/<section\b[^>]*>[\s\S]*?<\/section>/gi), entry => entry[0]);
  assert.match(sections[0], /^<section\b[^>]*\bid="summary-panel"/i, `${file}: overall status first`);
  assert.doesNotMatch(main, /<h1\b/i, file + ': no repeated dashboard title in the main content');
  if (file === 'example-status.html') {
    assert.equal((html.match(/<h1\b/gi) || []).length, 1);
    assert.match(html, /<header class="site-header">[\s\S]*?<h1\b[^>]*>[\s\S]*?<\/h1>[\s\S]*?<\/header>/);
  }
  const indicators = Array.from(sections[0].matchAll(/<h2\b[^>]*class="summary-label"[^>]*>([^<]+)<\/h2>/g), m => m[1]);
  assert.deepEqual(indicators, ['End-to-end status', 'Overall service status'], `${file}: two distinct statuses must lead the summary`);
  assert.deepEqual(Array.from(sections[1].matchAll(/data-metric="([^"]+)"/g), m => m[1]),
    ['delivery','graph','imap','calendar','contacts'], `${file}: show all five KPIs immediately below status`);
  const failureTable = main.match(/<table aria-label="Failed test history">([\s\S]*?)<\/table>/)[1];
  const failureColumns = Array.from(failureTable.matchAll(/<th scope="col">([^<]+)<\/th>/g), match => match[1]);
  assert.deepEqual(failureColumns, ['Date','Time','Test']);
  assert.match(main, /<nav [^>]*aria-label="Failed test history pages"/);
  const tablist = main.match(/<div\b[^>]*role="tablist"[^>]*>([\s\S]*?)<\/div>/);
  assert.ok(tablist && /\bhidden\b/.test(tablist[0].split('>')[0]), file + ': controls are hidden until enhanced');
  const tabs = Array.from(tablist[1].matchAll(/<button\b[^>]*role="tab"[^>]*aria-controls="([^"]+)"[^>]*>([^<]+)<\/button>/g));
  assert.deepEqual(tabs.map(match => match[2]), tabNames, file + ': tab order and labels');
  assert.deepEqual(tabs.map(match => match[1]), panelIds, file + ': stable panel fragments');
  assert.ok(tablist.index > main.indexOf(sections[1]) + sections[1].length, file + ': status and KPIs outside tabs');
  const panels = Array.from(main.matchAll(/<section\b[^>]*id="([^"]+)"[^>]*>/g)).filter(match => panelIds.includes(match[1]));
  assert.deepEqual(panels.map(match => match[1]), panelIds, file + ': no-script section order');
  assert.ok(panels.every(match => match.index > tablist.index && !/\bhidden\b/.test(match[0])), file + ': static sections accessible without JS');
  const cards = Array.from(main.matchAll(/<(?:article|div|section)\b[^>]*class="[^"]*\bchart-panel\b[^"]*"[^>]*>[\s\S]*?<h3[^>]*>([^<]+)<\/h3>/gi), m => m[1]);
  assert.deepEqual(cards, chartHeadings, `${file}: graph order must hold in the document and on mobile`);
  assert.doesNotMatch(main, /id="trace-scope"/);
  for (const id of ['transport','queue-age','hourly','interval']) {
    assert.match(main, new RegExp('<div id="' + id + '-chart" class="chart"></div>'));
    assert.match(main, new RegExp('<div id="' + id + '-legend" class="legend" role="group"'));
  }
  assert.match(main, /<details[^>]+id="probe-history" hidden>\s*<summary>Legacy synthetic probes<\/summary>[\s\S]*?id="probe-chart"[\s\S]*?<\/details>/);
  assert.match(main, /<details[^>]+id="interval-history" hidden>\s*<summary>Historical intervals and full scans<\/summary>[\s\S]*?id="interval-chart"[\s\S]*?<\/details>/);
  assert.match(main, /id="queue-age-metrics" aria-label="Pending queue ages"/);
  assert.doesNotMatch(main, /Daily data table|id="daily-(?:details|header|rows)"/i);
  const dnsSection = main.match(/<section\b[^>]*id="dns-monitoring"[^>]*>([\s\S]*?)<\/section>/)[1];
  assert.doesNotMatch(dnsSection, /\bdata-(?:group|metric|check)=/);
  assert.doesNotMatch(dnsSection, /<(?:form|input|select|textarea)\b|config\.ini|configuration example|DNS feature mockup|illustrative|proposed/i);
  for (const match of dnsSection.matchAll(/data-help=['"]([^'"]+)['"]/g)) {
    for (const key of match[1].split(/\s+/)) assert.ok(helpKeys.has(key), file + ': missing DNS tooltip source ' + key);
  }
}
console.log('Dashboard arithmetic, dates, service groups, trace gaps, five tabs, independent DNS controls/freshness, KPI order and graph layout passed.');
