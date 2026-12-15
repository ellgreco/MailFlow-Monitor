/* No external dependencies. Raw run records are aggregated locally in the browser. */
(function (root) {
  'use strict';
  const coreKeys = ['SMTP','GraphAuthentication','GraphMailAccess','GraphMail','MailCleanup','IMAPAuthentication','IMAPMail','CalendarCreate','Calendar','CalendarDelete','ContactCreate','Contacts','ContactDelete'];
  const transportKeys=['TenantQueueQuery','TraceQuery','TransportPending','TransportDelivery','TransportCoverage','TransportDetails'];
  const quarantineKeys=['QuarantineQuery','QuarantineDisposition'];
  const keys=[...coreKeys,...transportKeys,...quarantineKeys];
  const categories = [
    {id:'smtp',label:'Local SMTP',help:'check-SMTP',keys:['SMTP'],color:0,duration:r=>sumPassed(r,['SMTP'])},
    {id:'delivery',label:'Mail delivery',help:'metric-delivery',keys:['GraphMail'],color:5,duration:r=>passedMetric(r,'GraphMail','DeliverySeconds')},
    {id:'graph',label:'Graph Mail',help:'metric-graph',keys:['GraphAuthentication','GraphMailAccess','GraphMail'],color:1,duration:r=>passedMetric(r,'GraphMail','GraphVisibleSeconds')},
    {id:'imap',label:'IMAP',help:'metric-imap',keys:['IMAPAuthentication','IMAPMail'],color:2,duration:r=>passedMetric(r,'IMAPMail','ImapVisibleSeconds')},
    {id:'calendar',label:'Calendar',help:'metric-calendar',keys:['CalendarCreate','Calendar','CalendarDelete'],color:3,duration:r=>sumPassed(r,['CalendarCreate','Calendar','CalendarDelete'])},
    {id:'contacts',label:'Contacts',help:'metric-contacts',keys:['ContactCreate','Contacts','ContactDelete'],color:4,duration:r=>sumPassed(r,['ContactCreate','Contacts','ContactDelete'])},
    {id:'cleanup',label:'Mail cleanup',help:'check-MailCleanup',keys:['MailCleanup'],color:6,duration:r=>sumPassed(r,['MailCleanup'])},
    {id:'transport',label:'EXO trace query',help:'check-TraceQuery',keys:transportKeys,color:7,duration:r=>sumPassed(r,['TraceQuery'])},
    {id:'quarantine',label:'EXO quarantine query',help:'check-QuarantineQuery',keys:quarantineKeys,color:8,duration:r=>sumPassed(r,['QuarantineQuery'])}
  ];
  const numeric = x=>typeof x==='number' && Number.isFinite(x) && x>=0;
  const failures = new Set(['Failed','Timeout','Mismatch']);
  const executed = s=>s==='Passed'||failures.has(s);
  const statusOf=(r,k)=>r.Checks?.[k]?.Status;
  function passedMetric(r,k,metric) { return statusOf(r,k)==='Passed'&&numeric(r[metric])?r[metric]:null; }
  function sumPassed(r,names) {
    const values=names.map(k=>r.Checks?.[k]);
    return values.every(c=>c?.Status==='Passed'&&numeric(c.DurationSeconds))?values.reduce((sum,c)=>sum+c.DurationSeconds,0):null;
  }
  const defaultZone = 'Europe/Stockholm';
  const calendarClocks = new Map();
  function localClock(date, timeZone = defaultZone) {
    if (!calendarClocks.has(timeZone)) {
      calendarClocks.set(timeZone, new Intl.DateTimeFormat('en-GB', {timeZone, year:'numeric', month:'2-digit',
        day:'2-digit', hour:'2-digit', minute:'2-digit', second:'2-digit', hourCycle:'h23'}));
    }
    const parts = calendarClocks.get(timeZone).formatToParts(date);
    const p = Object.fromEntries(parts.filter(part => part.type !== 'literal').map(part => [part.type,part.value]));
    return {key:`${p.year}-${p.month}-${p.day}`, time:`${p.hour}:${p.minute}:${p.second}`, minute:Number(p.hour)*60+Number(p.minute), second:Number(p.second)};
  }
  function dayOffsets(date, timeZone) {
    // Around a DST transition, map wall-clock slots against both offsets. Normal days need only one.
    const midnight = Date.parse(date + 'T00:00:00Z');
    const offsets = new Set();
    for (const hours of [-24, 0, 24, 48]) {
      const instant = midnight + hours * 3600000;
      const local = localClock(new Date(instant), timeZone);
      offsets.add(Date.parse(local.key + 'T00:00:00Z') + local.minute * 60000 - instant);
    }
    return offsets;
  }
  function scheduledInstant(day, minute, offsets, timeZone) {
    const wall = Date.parse(day + 'T00:00:00Z') + minute * 60000;
    for (const offset of offsets) {
      const instant = wall - offset;
      if (offsets.size === 1) return instant;
      const local = localClock(new Date(instant), timeZone);
      if (local.key === day && local.minute === minute) return instant;
    }
    return null; // This local slot did not occur during the spring clock change.
  }
  function formatTraceRange(formatter, start, end) {
    // Intl.formatRange can collapse the repeated hour to one time, losing its changed offset.
    const zoneAt = instant => formatter.formatToParts(instant).find(part => part.type === 'timeZoneName')?.value;
    if (zoneAt(start) !== zoneAt(end)) return formatter.format(start) + ' – ' + formatter.format(end);
    return formatter.formatRange(start, end);
  }
  function shiftDay(key,delta) { const d=new Date(key+'T12:00:00Z'); d.setUTCDate(d.getUTCDate()+delta); return d.toISOString().slice(0,10); }
  function minuteOf(s) { const [h,m]=s.split(':').map(Number); return h*60+m; }
  function scheduleState(now,started,finished,settings,staleSeconds) {
    const local=localClock(now, settings.TimeZone); const start=minuteOf(settings.StartTime), end=minuteOf(settings.EndTime);
    const wall=local.minute+local.second/60;
    const startedDate=new Date(started), finishedDate=new Date(finished);
    const hasStarted=Number.isFinite(+startedDate)&&started;
    const hasFinished=Number.isFinite(+finishedDate)&&finished;
    const latestStart=hasStarted?localClock(startedDate, settings.TimeZone):null;
    const latestFinish=hasFinished?localClock(finishedDate, settings.TimeZone):null;
    const lastSlotDone=latestStart?.key===local.key&&latestStart.minute>=end&&hasFinished&&finishedDate>=startedDate&&finishedDate<=now;
    const age=hasFinished?(now-finishedDate)/1000:Infinity;
    const valid=Number.isFinite(age)&&age>=-60;
    if(wall<start) return {state:'paused',message:`Paused until today ${settings.StartTime}`,detail:'Outside scheduled monitoring hours.'};
    if(wall>=end&&(lastSlotDone||wall>=end+settings.MaxRunSeconds/60)) return {state:'paused',message:`Paused until tomorrow ${settings.StartTime}`,detail:'Outside scheduled monitoring hours.'};
    if(wall>=end) return {state:valid&&age<=staleSeconds?'active':'stale',message:'Final scheduled check',detail:'The final run may still be completing.'};
    if((!latestFinish||latestFinish.key!==local.key)&&wall<start+settings.MaxRunSeconds/60) return {state:'waiting',message:'Waiting for first check',detail:`Monitoring resumed at ${settings.StartTime}.`};
    if(!valid||age>staleSeconds) return {state:'stale',message:'Monitoring overdue',detail:'No recent completed check.'};
    return {state:'active',message:'Monitoring active',detail:`Result age: ${Math.max(0,Math.floor(age))} seconds`};
  }
  function summarize(runs,checkKeys,metric) {
    let pass=0,fail=0,skip=0,unrecorded=0,sum=0,samples=0;
    for(const run of runs) {
      for(const k of checkKeys){const s=statusOf(run,k);if(s==='Passed')pass++;else if(failures.has(s))fail++;else if(s==='Skipped'||s==='Pending')skip++;else unrecorded++;}
      if(metric){const v=metric(run);if(numeric(v)){sum+=v;samples++;}}
    }
    return {pass,fail,skip,unrecorded,executed:pass+fail,samples,avg:samples?sum/samples:null,failureRate:pass+fail?fail/(pass+fail)*100:null};
  }
  const observationSeries=[
    {id:'pending',label:'Pending',source:'Transport',field:'Pending',color:1},
    {id:'stuck',label:'Stuck',source:'Transport',field:'Stuck',color:2},
    {id:'failed',label:'Failed delivery',source:'Transport',field:'Failed',color:4},
    {id:'quarantine',label:'Quarantined',source:'Quarantine',field:'Quarantined',color:5},
    {id:'spam',label:'Spam-filtered',source:'Quarantine',field:'FilteredAsSpam',color:3},
    {id:'missing',label:'Unresolved missing',source:'Transport',field:'UnresolvedMissing',color:6}
  ];
  const hourMs = 3600000;
  const publicCount = value => Number.isSafeInteger(value) && value >= 0 && value <= 1000000000;
  function rollingWindow(snapshot, asOf, minutes) {
    if (snapshot?.WindowKind !== 'Rolling' || snapshot.Complete !== true || snapshot.LookbackMinutes !== minutes) return null;
    const start = timestampMillis(snapshot.WindowStartUtc), end = timestampMillis(snapshot.WindowEndUtc);
    const collected = timestampMillis(snapshot.CollectedUtc);
    const wholeSecond = value => !/\.\d*[1-9]\d*(?:Z|[+-]\d{2}:\d{2})$/i.test(value);
    if (![start,end,collected,asOf].every(Number.isFinite) || end % 1000 !== 0 ||
        !wholeSecond(snapshot.WindowStartUtc) || !wholeSecond(snapshot.WindowEndUtc) || end - start !== minutes * 60000 ||
        collected < end || collected > asOf + 60000) return null;
    return {start, end, collected};
  }
  function rollingTransport(snapshot, asOf) {
    if (snapshot?.Scope !== 'Tenant') return null;
    const window = rollingWindow(snapshot, asOf, 15);
    if (!window || !['Total','Pending','PendingMessages','Failed','Delivered'].every(key => publicCount(snapshot[key])) ||
        snapshot.PendingMessages > snapshot.Pending || (snapshot.PendingMessages === 0) !== (snapshot.Pending === 0) ||
        snapshot.Pending + snapshot.Failed + snapshot.Delivered > snapshot.Total) return null;
    return {...window, snapshot};
  }
  const rollingSeries = [
    {id:'pending', label:'Pending messages (15 min)', help:'rolling-pending', read:row => row?.PendingMessages, color:1},
    {id:'pendingRecipients', label:'Pending recipients (15 min)', help:'pending-recipients', read:row => row?.Pending, color:6},
    {id:'failed', label:'Failed deliveries (15 min)', help:'check-TransportDelivery', read:row => row?.Failed, color:4},
    {id:'delivered', label:'Delivered (15 min)', help:'trace-range', read:row => row?.Delivered, color:3}
  ];
  const rollingMetrics = [rollingSeries[0],
    {label:'Delivery failure rate (15 min)', help:'check-TransportDelivery', unit:'rate', color:4, read:row => rate(row,'Failed')},
    rollingSeries[3]];
  function rollingTransportHistory(runs, asOf) {
    const history = new Map();
    for (const run of runs) {
      if (!run.Transport && !run.Checks?.TraceQuery) continue;
      const state = run.Checks?.TraceQuery?.Status;
      const entry = state && state !== 'Passed' ? null : rollingTransport(run.Transport, asOf);
      const end = entry?.end ?? Math.floor(timestampMillis(run.StartedUtc) / 1000) * 1000;
      if (!Number.isFinite(end) || end > asOf + 60000) continue;
      const previous = history.get(end);
      if (!entry || !previous || entry.collected >= previous.collected) history.set(end, entry);
    }
    return history;
  }
  function rollingDailyPeaks(history, timeZone = defaultZone) {
    const days = new Map();
    for (const entry of history.values()) {
      if (!entry) continue;
      const key = localClock(new Date(entry.end), timeZone).key;
      if (!days.has(key)) days.set(key, {});
      const day = days.get(key);
      for (const series of rollingSeries) {
        const value = series.read(entry.snapshot);
        if (numeric(value)) day[series.id] = Math.max(day[series.id] ?? 0, value);
      }
    }
    return days;
  }
  function rollingMetric(metric, current, history, intervalMinutes) {
    const value = metric.read(current.snapshot), from = current.end - 24 * hourMs;
    const entries = [...history.entries()].filter(([end]) => end >= from && end < current.end).sort((a,b) => a[0] - b[0]);
    const previous = entries.at(-1), gap = 1.5 * intervalMinutes * 60000;
    const priorValue = previous?.[1] ? metric.read(previous[1].snapshot) : null;
    const delta = previous && current.end - previous[0] <= gap && numeric(value) && numeric(priorValue) ? value - priorValue : null;
    entries.push([current.end, current]);
    const trend = [], positions = [];
    let last;
    for (const [end, entry] of entries) {
      const position = (end - from) / (24 * hourMs);
      if (last !== undefined && end - last > gap) { trend.push(null); positions.push(position); }
      trend.push(entry ? metric.read(entry.snapshot) : null);
      positions.push(position);
      last = end;
    }
    return {value, delta, trend, positions, changeHint:'Prior 15-minute snapshot unavailable'};
  }
  const tenantSeries = observationSeries.filter(item => item.id !== 'missing').map(item =>
    ({...item, help:{pending:'pending-recipients', stuck:'check-TransportPending', failed:'check-TransportDelivery', quarantine:'quarantined', spam:'spam-filtered'}[item.id], label:item.id === 'stuck' ? 'Past pending-age threshold' : item.label}));
  function tenantHour(snapshot, asOf) {
    if (snapshot?.Scope !== 'Tenant' || snapshot.WindowKind || snapshot.Complete !== true || !Number.isFinite(asOf)) return null;
    const start = timestampMillis(snapshot.WindowStartUtc);
    const end = timestampMillis(snapshot.WindowEndUtc);
    if (!Number.isFinite(start) || start % hourMs !== 0 || end - start !== hourMs || end > asOf + 60000) return null;
    return start;
  }
  function tenantHours(runs, asOf) {
    const groups = {Transport: new Map(), Quarantine: new Map()};
    for (const run of runs) {
      for (const source of Object.keys(groups)) {
        const snapshot = run[source];
        const start = tenantHour(snapshot, asOf);
        if (start === null) continue;
        const timestamp = timestampMillis(snapshot.CollectedUtc);
        const collected = Number.isFinite(timestamp) ? timestamp : timestampMillis(run.FinishedUtc);
        if (!Number.isFinite(collected) || collected < start + hourMs || collected > asOf + 60000) continue;
        const existing = groups[source].get(start);
        if (!existing || collected >= existing.collected) groups[source].set(start, {snapshot, collected});
      }
    }
    return groups;
  }
  function tenantDailyPeaks(hours, timeZone = defaultZone) {
    const days = new Map();
    for (const source of Object.keys(hours)) {
      for (const [start, entry] of hours[source]) {
        const date = localClock(new Date(start), timeZone).key;
        if (!days.has(date)) days.set(date, {});
        const day = days.get(date);
        for (const series of tenantSeries) {
          const value = entry.snapshot[series.field];
          if (series.source === source && numeric(value)) day[series.id] = Math.max(day[series.id] ?? 0, value);
        }
      }
    }
    return days;
  }
  function rate(snapshot, key) {
    return numeric(snapshot?.[key]) && numeric(snapshot.Total) && snapshot.Total > 0
      ? snapshot[key] / snapshot.Total * 100 : null;
  }
  const tenantMetrics = {
    Transport: [
      {label:'Delivery failure rate', help:'check-TransportDelivery', unit:'rate', color:4, read: row => rate(row, 'Failed')},
      {label:'Pending', help:'pending-recipients check-TransportPending', color:1, read: row => row?.Pending},
      {label:'Past pending-age threshold', help:'check-TransportPending', color:2, read: row => row?.Stuck}
    ],
    Quarantine: [
      {label:'Quarantined deliveries', help:'quarantined', color:5, read: row => row?.Quarantined},
      {label:'Quarantine rate', help:'quarantine-rate', unit:'rate', color:5, read: row => rate(row, 'Quarantined')},
      {label:'Spam-filtered deliveries', help:'spam-filtered', color:3, read: row => row?.FilteredAsSpam}
    ]
  };
  function hourlyMetric(metric, latest, start, history) {
    const value = metric.read(latest);
    const previous = metric.read(history.get(start - hourMs)?.snapshot);
    const delta = numeric(value) && numeric(previous) ? value - previous : null;
    const trend = Array.from({length:24}, (_, i) => {
      const row = i === 23 ? latest : history.get(start - (23 - i) * hourMs)?.snapshot;
      return metric.read(row);
    });
    return {value, delta, trend};
  }
  const pendingEarlier = row => row?.PreviousPendingAssessed === true ? row.PreviouslyPendingMessages : null;
  const intervalSeries = [
    {id:'pending', label:'New pending messages', help:'new-pending', read:row => row?.PendingMessages, color:1},
    {id:'previousPending', label:'Previously pending messages', help:'previous-pending', read:pendingEarlier, color:6},
    {id:'stuck', label:'Past threshold (recipients)', help:'check-TransportPending', read:row => row?.PreviousPendingAssessed === true ? row.Stuck : null, color:2},
    {id:'failed', label:'Failed recipient deliveries', help:'check-TransportDelivery', read:row => row?.Failed, color:4}
  ];
  const intervalMetrics = [
    intervalSeries[0], {...intervalSeries[1], gauge:true}, tenantMetrics.Transport[0]
  ];
  const queueSeries = {id:'tenantPending', label:'Pending messages (60 min)', help:'check-TenantQueueQuery', color:7};
  const queueAgeSeries = [
    {id:'oldest', label:'Oldest pending age', help:'queue-age', color:2},
    {id:'average', label:'Average pending age', help:'queue-age', color:6}
  ];
  function tenantQueueReading(snapshot, asOf) {
    if (snapshot?.Complete !== true || !Number.isFinite(asOf)) return null;
    const start = timestampMillis(snapshot.WindowStartUtc), end = timestampMillis(snapshot.WindowEndUtc);
    const collected = timestampMillis(snapshot.CollectedUtc);
    const utcDay = 24 * hourMs;
    const count = snapshot.PendingMessages, recipients = snapshot.PendingRecipients;
    if (!publicCount(count) || !publicCount(recipients) || recipients < count) return null;
    if (snapshot.WindowKind === 'Rolling') {
      if (!rollingWindow(snapshot, asOf, 60) || (count === 0) !== (recipients === 0) ||
          !publicCount(snapshot.Stuck) || snapshot.Stuck > recipients || !publicCount(snapshot.StuckAfterMinutes) || snapshot.StuckAfterMinutes < 1) return null;
      const oldest = snapshot.OldestPendingSeconds, average = snapshot.AveragePendingSeconds;
      if (recipients === 0 ? oldest !== null || average !== null :
          !numeric(oldest) || !numeric(average) || average > oldest || oldest > (collected - start) / 1000 + .001) return null;
      return {scope:'Rolling:60', start, end, collected, count, recipients, stuck:snapshot.Stuck,
        threshold:snapshot.StuckAfterMinutes, oldest, average};
    }
    if (snapshot.WindowKind || snapshot.LookbackMinutes !== undefined || ![start,end,collected].every(Number.isFinite) ||
        start !== (Math.floor(end / utcDay) - 89) * utcDay || collected < end || collected > asOf + 60000) return null;
    return {scope:'LegacyFull', start, end, collected, count, recipients};
  }
  function tenantQueueHistory(runs, asOf) {
    const scans = new Map();
    for (const run of runs) {
      const state = run.Checks?.TenantQueueQuery?.Status;
      if (!run.TenantQueue && !state) continue;
      const reading = state && state !== 'Passed' ? null : tenantQueueReading(run.TenantQueue, asOf);
      const end = reading ? reading.end : Math.floor(timestampMillis(run.StartedUtc) / 1000) * 1000;
      if (Number.isFinite(end) && end <= asOf + 60000) scans.set(end, reading);
    }
    return scans;
  }
  function tenantQueueTrend(current, scans, intervalMinutes, field = 'count') {
    const from = current.end - 24 * hourMs;
    const entries = [...scans.entries()].filter(([end]) => end >= from && end < current.end).sort((a,b) => a[0] - b[0]);
    const previous = entries.at(-1);
    const gap = 1.5 * intervalMinutes * 60000;
    const comparable = reading => reading?.scope === current.scope && numeric(reading[field]);
    const delta = previous && comparable(previous[1]) && numeric(current[field]) && current.end - previous[0] <= gap
      ? current[field] - previous[1][field] : null;
    entries.push([current.end, current]);
    const trend = [], positions = [];
    let last;
    for (const [end, reading] of entries) {
      const position = (end - from) / (24 * hourMs);
      if (last !== undefined && end - last > gap) { trend.push(null); positions.push(position); }
      trend.push(comparable(reading) ? reading[field] : null);
      positions.push(position);
      last = end;
    }
    return {delta, trend, positions};
  }
  function traceInterval(snapshot, asOf) {
    if (snapshot?.Scope !== 'Tenant' || snapshot.WindowKind !== 'SinceLastRun' || snapshot.Complete !== true) return null;
    if (!['FirstRun','PreviousSuccess','CoverageReset'].includes(snapshot.BaselineKind)) return null;
    const start = timestampMillis(snapshot.WindowStartUtc);
    const end = timestampMillis(snapshot.WindowEndUtc);
    const collected = timestampMillis(snapshot.CollectedUtc);
    if (![start,end,collected,asOf].every(Number.isFinite) || start >= end || end > collected || collected > asOf + 60000) return null;
    return {start, end, collected, snapshot};
  }
  function transportIntervals(runs, asOf) {
    const history = new Map();
    for (const run of runs) {
      if (run.Checks?.TraceQuery && run.Checks.TraceQuery.Status !== 'Passed') continue;
      const entry = traceInterval(run.Transport, asOf);
      if (!entry) continue;
      const prior = history.get(entry.end);
      if (!prior || entry.collected >= prior.collected) history.set(entry.end, entry);
    }
    return history;
  }
  function intervalDailyPeaks(intervals, timeZone = defaultZone) {
    const days = new Map();
    for (const entry of intervals.values()) {
      const date = localClock(new Date(entry.end), timeZone).key;
      if (!days.has(date)) days.set(date, {});
      const day = days.get(date);
      for (const series of intervalSeries) {
        const value = series.read(entry.snapshot);
        if (numeric(value)) day[series.id] = Math.max(day[series.id] ?? 0, value);
      }
    }
    return days;
  }
  function intervalMetric(metric, current, history, intervalMinutes) {
    const value = metric.read(current.snapshot);
    const prior = current.snapshot.BaselineKind === 'PreviousSuccess' ? history.get(current.start) : null;
    const previous = metric.read(prior?.snapshot);
    const spanMinutes = entry => Math.round((entry.end - entry.start) / 60000);
    const comparable = prior && (metric.unit === 'rate' || metric.gauge || spanMinutes(prior) === spanMinutes(current));
    const delta = comparable && numeric(value) && numeric(previous) ? value - previous : null;
    const changeHint = prior && !comparable ? 'Different interval lengths' : 'Prior interval unavailable';

    // Position observations by collection interval end to preserve overnight and missing-run gaps.
    const first = current.end - 24 * hourMs;
    const entries = [...history.values()].filter(entry => entry.end >= first && entry.end < current.end);
    entries.sort((a,b) => a.end - b.end);
    entries.push(current);
    const trend = [], positions = [];
    let previousEnd;
    for (const entry of entries) {
      const position = (entry.end - first) / (24 * hourMs);
      if (previousEnd !== undefined && (entry.start !== previousEnd || entry.snapshot.BaselineKind !== 'PreviousSuccess' ||
          entry.end - previousEnd > 1.5 * intervalMinutes * 60000)) {
        trend.push(null);
        positions.push(position);
      }
      trend.push(metric.read(entry.snapshot));
      positions.push(position);
      previousEnd = entry.end;
    }
    return {value, delta, changeHint, trend, positions};
  }
  function observationMax(runs,series){
    const values=runs.filter(r=>!r[series.source]?.Scope).filter(r=>statusOf(r,series.source==='Transport'?'TraceQuery':'QuarantineQuery')==='Passed').map(r=>r[series.source]?.[series.field]).filter(numeric);
    return values.length?Math.max(...values):null;
  }
  function traceSampleAverage(runs){
    let sum=0,count=0;for(const r of runs){const t=r.Transport;if(!t?.Scope&&statusOf(r,'TransportDetails')==='Passed'&&numeric(t?.TransportSamples)&&t.TransportSamples>0&&numeric(t.TransportSecondsSum)){sum+=t.TransportSecondsSum;count+=t.TransportSamples;}}
    return {avg:count?sum/count:null,samples:count};
  }
  // PowerShell can emit seven fractional digits. The ECMAScript date-time format uses milliseconds.
  function timestampMillis(value) {
    if (typeof value !== 'string') return NaN;
    return Date.parse(value.replace(/(\.\d{3})\d+(?=Z$|[+-]\d{2}:\d{2}$)/i, '$1'));
  }
  function countRunStatuses(runs, field) {
    let assessed = 0, nonOperational = 0;
    for (const run of runs) {
      const status = run[field];
      if (status !== 'Operational' && status !== 'Degraded' && status !== 'Failed') continue;
      assessed++;
      if (status !== 'Operational') nonOperational++;
    }
    return { assessed, nonOperational };
  }
  function retainedRunTimes(run, asOf) {
    const start = timestampMillis(run?.StartedUtc), finish = timestampMillis(run?.FinishedUtc);
    if (!Number.isFinite(start) || !Number.isFinite(finish) || finish < start || finish > +asOf + 60000) return null;
    if (!run.Checks || typeof run.Checks !== 'object' || Array.isArray(run.Checks)) return null;
    return {start, finish};
  }

  function failureHistory(runs, asOf) {
    const entries = [];
    let validRuns = 0;
    for (const run of runs) {
      const times = retainedRunTimes(run, asOf);
      if (!times) continue;
      validRuns++;
      for (const key of keys) {
        if (!failures.has(statusOf(run, key))) continue;
        const checkTime = timestampMillis(run.Checks[key].CheckedUtc);
        const time = checkTime >= times.start && checkTime <= times.finish ? checkTime : times.finish;
        entries.push({key, time});
      }
    }
    entries.sort((a, b) => b.time - a.time);
    return {entries, validRuns};
  }

  function failurePage(entries, requestedPage) {
    const pageSize = 25;
    const pages = Math.ceil(entries.length / pageSize);
    const page = Math.max(1, Math.min(Number.isSafeInteger(requestedPage) ? requestedPage : 1, pages));
    const offset = (page - 1) * pageSize;
    return {page, pages, entries: entries.slice(offset, offset + pageSize)};
  }

  function historyFor(data,days,now,settings) {
    const timeZone = settings.TimeZone || defaultZone;
    const current=localClock(now, timeZone), first=shiftDay(current.key,1-days);
    const valid = [];
    for (const run of data.Runs) {
      const times = retainedRunTimes(run, now);
      if (times) valid.push({run, start: times.start, ...localClock(new Date(times.start), timeZone)});
    }
    valid.sort((a,b) => a.start - b.start);
    const hours = tenantHours(valid.map(item => item.run), +now);
    const peaks = tenantDailyPeaks(hours, timeZone);
    const intervals = transportIntervals(valid.map(item => item.run), +now);
    const intervalPeaks = intervalDailyPeaks(intervals, timeZone);
    const rolling = rollingTransportHistory(valid.map(item => item.run), +now);
    const rollingPeaks = rollingDailyPeaks(rolling, timeZone);
    const queueAgePeaks = new Map();
    const queues = tenantQueueHistory(valid.map(item => item.run), +now);
    for (const [end, reading] of queues) {
      if (!reading) continue;
      const key = localClock(new Date(end), timeZone).key;
      const peaks = reading.scope === 'Rolling:60' ? rollingPeaks : intervalPeaks;
      if (!peaks.has(key)) peaks.set(key, {});
      const day = peaks.get(key);
      day.tenantPending = Math.max(day.tenantPending ?? 0, reading.count);
      if (reading.scope === 'Rolling:60') {
        day.stuck = Math.max(day.stuck ?? 0, reading.stuck);
        if (!queueAgePeaks.has(key)) queueAgePeaks.set(key, {});
        for (const series of queueAgeSeries) {
          if (numeric(reading[series.id])) {
            const ages = queueAgePeaks.get(key);
            ages[series.id] = Math.max(ages[series.id] ?? 0, reading[series.id]);
          }
        }
      }
    }
    const groups=new Map();for(const item of valid){if(item.key>=first&&item.key<=current.key){if(!groups.has(item.key))groups.set(item.key,[]);groups.get(item.key).push(item.run);}}
    const daily=Array.from({length:days},(_,i)=>{const date=shiftDay(first,i);const runs=groups.get(date)||[];return {date,runs:runs.length,tenantPeaks:peaks.get(date) ?? {},intervalPeaks:intervalPeaks.get(date) ?? {},rollingPeaks:rollingPeaks.get(date) ?? {},queueAgePeaks:queueAgePeaks.get(date) ?? {},all:summarize(runs,keys),observations:Object.fromEntries(observationSeries.map(c=>[c.id,observationMax(runs,c)])),traceSample:traceSampleAverage(runs),categories:Object.fromEntries(categories.map(c=>[c.id,summarize(runs,c.keys,c.duration)]))};});
    const runs=[...groups.values()].flat();
    // Coverage is estimated using the CURRENT schedule, from the first observed
    // run onward. Only elapsed slots whose deadline has passed are eligible.
    const start=minuteOf(settings.StartTime),end=minuteOf(settings.EndTime),interval=settings.IntervalMinutes;
    const firstObserved=valid[0];const seenSlots=new Set();
    for(const item of valid){if(item.minute>=start&&item.minute<end+interval){const slot=Math.min(end,start+Math.floor((item.minute-start)/interval)*interval);seenSlots.add(`${item.key}:${slot}`);}}
    let expected=0,observed=0;
    if (firstObserved) {
      for (const day of daily) {
        if (day.date < firstObserved.key) continue;
        const offsets = dayOffsets(day.date, timeZone);
        for (let slot = start; slot <= end; slot += interval) {
          if (day.date === firstObserved.key && slot + interval <= firstObserved.minute) continue;
          const instant = scheduledInstant(day.date, slot, offsets, timeZone);
          if (instant === null || instant + settings.MaxRunSeconds * 1000 > +now) continue;
          expected++;
          if (seenSlots.has(`${day.date}:${slot}`)) observed++;
        }
      }
    }
    return {daily,hours,intervals,rolling,queues,validRuns:valid.length,invalidRuns:data.Runs.length-valid.length,runs:runs.length,all:summarize(runs,keys),endToEndRuns:countRunStatuses(runs,'EndToEndStatus'),serviceRuns:countRunStatuses(runs,'ServiceStatus'),interrupted:runs.filter(r=>r.RunState==='TimedOut'||r.RunState==='Aborted').length,expected,observed,missing:expected-observed,
      categories:Object.fromEntries(categories.map(c=>[c.id,summarize(runs,c.keys,c.duration)])),traceSample:traceSampleAverage(runs),groups:[{label:'Local SMTP server',...summarize(runs,['SMTP'])},{label:'Exchange Online mailbox services',...summarize(runs,coreKeys.filter(k=>k!=='SMTP'))},...((settings.TraceEnabled||runs.some(r=>r.Checks?.TenantQueueQuery||r.Checks?.TraceQuery||r.Checks?.QuarantineQuery))?[{label:'EXO transport',...summarize(runs,transportKeys)},{label:'EXO quarantine',...summarize(runs,quarantineKeys)}]:[])]};
  }
  // Export pure functions for deterministic Node tests, without a DOM.
  function enableDashboardTabs(tablist, doc, win, onSelect) {
    const tabs = Array.from(tablist.querySelectorAll('[role="tab"]'));
    const panels = tabs.map(tab => doc.getElementById(tab.getAttribute('aria-controls')));
    const helpReturn = doc.getElementById('help-return');
    function activate(index) {
      tabs.forEach((tab, i) => {
        const active = i === index;
        tab.setAttribute('aria-selected', String(active));
        tab.tabIndex = active ? 0 : -1;
        panels[i].hidden = !active;
      });
      helpReturn.setAttribute('href', '#' + panels[index].id);
      onSelect(panels[index].id);
    }
    function applyFragment() {
      // Keep the return destination when the reader opens Help from a tab.
      if (win.location.hash === '#test-help' && tabs.some(tab => tab.getAttribute('aria-selected') === 'true')) return;
      const target = doc.getElementById(win.location.hash.slice(1));
      const index = panels.findIndex(panel => target && panel.contains(target));
      activate(index < 0 ? 0 : index);
    }
    function select(index) {
      activate(index);
      const fragment = '#' + panels[index].id;
      if (win.location.hash !== fragment) {
        try {
          win.history.replaceState(win.history.state, '', fragment);
        } catch {
          win.location.hash = fragment;
        }
      }
    }
    tabs.forEach((tab, index) => {
      panels[index].setAttribute('role', 'tabpanel');
      panels[index].setAttribute('aria-labelledby', tab.id);
      panels[index].tabIndex = 0;
      tab.addEventListener('click', () => select(index));
      tab.addEventListener('keydown', event => {
        const next = {ArrowLeft:(index + tabs.length - 1) % tabs.length,
          ArrowRight:(index + 1) % tabs.length, Home:0, End:tabs.length - 1}[event.key];
        if (next === undefined || event.altKey || event.ctrlKey || event.metaKey) return;
        event.preventDefault();
        select(next);
        tabs[next].focus();
      });
    });
    applyFragment();
    tablist.hidden = false;
    win.addEventListener('hashchange', applyFragment);
  }

  function enableHelpBubbles(doc, win) {
    const messages = new Map(Array.from(doc.querySelectorAll('#test-help [id^="help-"]'),
      source => [source.id.slice(5), source.textContent.trim().replace(/\s+/g, ' ')]));
    for (const term of doc.querySelectorAll('#test-help [data-check]')) {
      messages.set('check-' + term.dataset.check, term.nextElementSibling.textContent.trim());
    }
    const bubble = doc.createElement('div');
    bubble.id = 'dashboard-tooltip';
    bubble.className = 'help-bubble';
    bubble.setAttribute('role', 'tooltip');
    bubble.hidden = true;
    doc.body.append(bubble);
    let active, dismissed, closeTimer, pinned = false;

    function close() {
      win.clearTimeout(closeTimer);
      if (active) {
        const ids = (active.getAttribute('aria-describedby') || '').split(/\s+/).filter(id => id && id !== bubble.id);
        if (ids.length) active.setAttribute('aria-describedby', ids.join(' '));
        else active.removeAttribute('aria-describedby');
      }
      bubble.hidden = true;
      active = null;
      pinned = false;
    }
    function place() {
      const anchor = active.getBoundingClientRect();
      const size = bubble.getBoundingClientRect();
      const width = doc.documentElement.clientWidth, height = win.innerHeight, gap = 10;
      if (anchor.bottom < 0 || anchor.top > height || anchor.right < 0 || anchor.left > width) { close(); return; }
      const left = Math.max(gap, Math.min(width - size.width - gap, anchor.left + (anchor.width - size.width) / 2));
      const top = anchor.bottom + gap + size.height <= height - gap ? anchor.bottom + gap : anchor.top - size.height - gap;
      bubble.style.left = left + 'px';
      bubble.style.top = Math.max(gap, Math.min(height - size.height - gap, top)) + 'px';
    }
    function open(target) {
      if (!target || target === dismissed) return;
      const explanation = target.dataset.help.split(/\s+/).map(key => messages.get(key)).filter(Boolean).join('\n\n');
      if (!explanation) return;
      win.clearTimeout(closeTimer);
      if (active === target) return;
      close();
      active = target;
      bubble.textContent = [target.dataset.helpValue, explanation].filter(Boolean).join('\n\n');
      const ids = (target.getAttribute('aria-describedby') || '').split(/\s+/).filter(Boolean);
      target.setAttribute('aria-describedby', [...ids, bubble.id].join(' '));
      bubble.hidden = false;
      place();
    }
    function closeAfterPointerLeaves() {
      win.clearTimeout(closeTimer);
      closeTimer = win.setTimeout(() => {
        if (!active || pinned || active.contains(doc.activeElement) || active.matches(':hover') || bubble.matches(':hover')) return;
        close();
      }, 180);
    }
    const triggerAt = target => target?.closest?.('[data-help]');
    doc.addEventListener('pointerover', event => {
      if (event.pointerType === 'touch') return;
      if (bubble.contains(event.target)) win.clearTimeout(closeTimer);
      else open(triggerAt(event.target));
    });
    doc.addEventListener('pointerout', event => {
      if (event.pointerType === 'touch') return;
      if (dismissed?.contains(event.target) && !dismissed.contains(event.relatedTarget)) dismissed = null;
      closeAfterPointerLeaves();
    });
    doc.addEventListener('focusin', event => {
      const target = triggerAt(event.target);
      if (target) open(target);
      else close();
    });
    doc.addEventListener('focusout', event => {
      if (dismissed?.contains(event.target)) dismissed = null;
      closeAfterPointerLeaves();
    });
    function toggle(target) {
      if (active === target && pinned) {
        dismissed = target;
        close();
      } else {
        dismissed = null;
        open(target);
        pinned = active === target;
      }
    }
    doc.addEventListener('click', event => {
      if (bubble.contains(event.target)) return;
      const target = triggerAt(event.target);
      if (target) toggle(target);
      else close();
    });
    doc.addEventListener('keydown', event => {
      if (event.key === 'Escape' && active) {
        dismissed = active;
        close();
        return;
      }
      if ((event.key === 'Enter' || event.key === ' ') && !event.target.closest('button,a,input,select,textarea,summary')) {
        const target = triggerAt(event.target);
        if (target) { event.preventDefault(); toggle(target); }
      }
    });
    win.addEventListener('resize', close);
    win.addEventListener('hashchange', close);
    win.addEventListener('scroll', event => {
      if (!active || bubble.contains(event.target)) return;
      // Automatic scrolling can finish after focus or pointer entry has opened help.
      if (active.contains(doc.activeElement) || active.matches(':hover')) place();
      else close();
    }, true);
  }

  function withHelp(element, keys, focusable = true) {
    element.dataset.help = keys;
    if (focusable) element.setAttribute('tabindex', '0');
    return element;
  }

  function dnsSnapshotState(snapshot, now = new Date()) {
    if (snapshot?.Enabled !== true) return {state:'disabled', status:'Disabled', label:'Disabled', cls:'skipped', message:'DNS monitoring is disabled.'};
    const unavailable = {state:'unavailable', status:'Unknown', label:'Unknown', cls:'unknown', message:'Current DNS observations are unavailable.'};
    const checked = timestampMillis(snapshot.CheckedUtc), finished = timestampMillis(snapshot.FinishedUtc);
    const expires = timestampMillis(snapshot.ExpiresUtc), instant = +now;
    if (![checked,finished,expires,instant].every(Number.isFinite) || !Array.isArray(snapshot.Domains) || !snapshot.Domains.length ||
        finished < checked || expires < finished || checked > instant + 60000 || finished > instant + 60000) return unavailable;
    if (instant >= expires) return {state:'stale', status:'Unknown', label:'Unknown / stale', cls:'stale', message:'DNS observations are stale. Showing last observed results.'};
    const status = ['Operational','Degraded','Unknown'].includes(snapshot.Status) ? snapshot.Status : 'Unknown';
    return {state:'current', status, label:status, cls:status.toLowerCase(), message:'DNS results are current.'};
  }
  function enableDnsPanel(panel, snapshot, win, now = () => new Date()) {
    if (!panel) return null;
    const groups = Array.from(panel.querySelectorAll('details[data-dns-group]'));
    for (const group of groups) {
      const key = 'mailflow-dns-group:' + win.location.pathname + ':' + group.dataset.dnsGroup;
      try { const saved = win.sessionStorage.getItem(key); if (saved !== null) group.open = saved === '1'; } catch {}
      group.addEventListener('toggle', () => {
        try { win.sessionStorage.setItem(key, group.open ? '1' : '0'); } catch {}
      });
    }
    panel.querySelector('#dns-expand-all')?.addEventListener('click', () => groups.forEach(group => group.open = true));
    panel.querySelector('#dns-collapse-all')?.addEventListener('click', () => groups.forEach(group => group.open = false));
    const actions = panel.querySelector('#dns-group-actions');
    if (actions) actions.hidden = !groups.length;
    function refresh() {
      const state = dnsSnapshotState(snapshot, now());
      const status = panel.querySelector('#dns-status'), note = panel.querySelector('#dns-freshness');
      if (status) { status.textContent = state.label; status.className = 'pill ' + state.cls; }
      if (note) note.textContent = state.message;
      for (const group of groups) {
        const badge = group.querySelector(':scope > summary [data-dns-badge]');
        if (!badge) continue;
        const observed = ['Operational','Degraded','Unknown'].includes(group.dataset.dnsStatus) ? group.dataset.dnsStatus : 'Unknown';
        badge.textContent = state.state === 'current' ? observed : state.label;
        badge.className = 'pill group-status ' + (state.state === 'current' ? observed.toLowerCase() : state.cls);
      }
    }
    refresh();
    return refresh;
  }

  if(typeof module!=='undefined'&&module.exports){module.exports={dnsSnapshotState,enableDnsPanel,failureHistory,failurePage,enableDashboardTabs,rollingWindow,rollingTransport,rollingTransportHistory,rollingDailyPeaks,rollingMetric,rollingMetrics,tenantQueueReading,tenantQueueHistory,tenantQueueTrend,traceInterval,transportIntervals,intervalDailyPeaks,intervalMetric,intervalMetrics,tenantHour,tenantHours,tenantDailyPeaks,hourlyMetric,tenantMetrics,timestampMillis,localClock,formatTraceRange,shiftDay,scheduleState,historyFor,summarize,categories,keys,coreKeys,transportKeys,quarantineKeys,observationMax,traceSampleAverage,observationSeries};return;}
  const $=id=>document.getElementById(id);
  const settings=JSON.parse($('dashboard-settings').textContent);
  const preview=document.body.dataset.preview==='true';
  const now=()=>preview?new Date('2026-12-04T20:43:00Z'):new Date();
  const latestTrace=JSON.parse($('trace-latest').textContent);
  const traceVisible=Boolean(latestTrace.Enabled);
  $('tenant-note').textContent = traceVisible ? 'Tenant snapshots: transport receipts from the last 15 minutes; pending queue receipts from the last 60 minutes. Small graphs compare the last 24 hours.' : 'Message trace monitoring is disabled in configuration.';
  $('transport-panel').hidden = !traceVisible;
  const groups=Array.from(document.querySelectorAll('details[data-group]'));
  const initialBadges=groups.map(g=>{const b=g.querySelector(':scope > summary .group-status');return {b,checked:g.dataset.checked,text:b.textContent,cls:b.className};});
  const initialPanelState = $('summary-panel').dataset.state;
  const statusIndicators = [$('overall'), $('exchange-status')].map(element => ({
    element, text: element.textContent, className: element.className
  }));
  groups.forEach(g=>{const key='mailflow-group:'+location.pathname+':'+g.dataset.group;try{const saved=sessionStorage.getItem(key);if(saved!==null)g.open=saved==='1';}catch{}g.addEventListener('toggle',()=>{try{sessionStorage.setItem(key,g.open?'1':'0');}catch{}});});
  $('group-actions').hidden=false;
  $('expand-all').addEventListener('click',()=>groups.forEach(g=>g.open=true));
  $('collapse-all').addEventListener('click',()=>groups.forEach(g=>g.open=false));
  function freshness(){
    const state=scheduleState(now(),$('checked').dataset.started,$('checked').dateTime,settings,Number($('freshness').dataset.maxAge));
    const stale=state.state==='stale';const quiet=state.state==='paused'||state.state==='waiting';
    for (const indicator of statusIndicators) {
      indicator.element.textContent = stale ? 'Unknown / stale' : indicator.text;
      indicator.element.className = stale ? 'stale' : indicator.className;
    }
    $('summary-panel').dataset.state=state.state==='active'?initialPanelState:state.state;
    $('monitor-state').textContent=state.message;$('monitor-state').className='monitor-state '+state.state;
    $('freshness').textContent=quiet ? state.detail + ' Showing last known results.' : state.detail;$('freshness').className=stale?'stale':'';
    for(const entry of initialBadges){const age=(+now()-Date.parse(entry.checked))/1000;const groupStale=!quiet&&(stale||!Number.isFinite(age)||age>Number($('freshness').dataset.maxAge)||age < -60);entry.b.textContent=groupStale?'Stale':entry.text;entry.b.className=groupStale?'pill group-status stale':entry.cls;}
  }
  freshness();if(!preview)setInterval(freshness,1000);
  const fmtSec=v=>numeric(v)?v.toLocaleString('en-GB',{maximumFractionDigits:3})+' s':'—';
  const fmtAge=v=>numeric(v)?(v/60).toLocaleString('en-GB',{maximumFractionDigits:1})+' min':'—';
  const fmtPct=v=>numeric(v)?v.toLocaleString('en-GB',{minimumFractionDigits:1,maximumFractionDigits:2})+'%':'—';
  const fmtCount=v=>v.toLocaleString('en-GB');
  const shortDay=d=>new Date(d+'T12:00:00Z').toLocaleDateString('en-GB',{day:'numeric',month:'short',timeZone:'UTC'});
  function node(tag,text,cls){const n=document.createElement(tag);if(text!==undefined)n.textContent=text;if(cls)n.className=cls;return n;}
  function svgNode(tag,attrs={},text){const n=document.createElementNS('http://www.w3.org/2000/svg',tag);for(const [k,v] of Object.entries(attrs))n.setAttribute(k,String(v));if(text!==undefined)n.textContent=text;return n;}
  function newSvg(w,h,label){const svg=svgNode('svg',{viewBox:`0 0 ${w} ${h}`,role:'img','aria-label':label});svg.append(svgNode('title',{},label));return svg;}
  const selectedLatency = new Set(['delivery', 'graph', 'imap', 'calendar', 'contacts']);
  const traceCharts = [
    {id:'transport', field:'rollingPeaks', kind:'rollingCounts', help:'transport-history',
      series:[queueSeries, ...rollingSeries, {id:'stuck',label:'Past pending-age threshold (60 min)',help:'check-TransportPending',color:2}],
      empty:'No complete rolling transport or queue snapshots for this period.'},
    {id:'queue-age', field:'queueAgePeaks', kind:'queueAge', help:'queue-age-history', series:queueAgeSeries,
      empty:'No pending-age measurements in complete 60-minute queue snapshots for this period.'},
    {id:'hourly', field:'tenantPeaks', kind:'tenantCounts', series:tenantSeries,
      help:'hourly-history', empty:'No complete hourly measurements for this period.'},
    {id:'interval', field:'intervalPeaks', kind:'intervalCounts', help:'interval-history', legacyPanel:'interval-history',
      series:[{...queueSeries,label:'Historical full-scan pending messages'}, ...intervalSeries],
      empty:'No historical interval or full-scan measurements for this period.'},
    {id:'probe', field:'observations', kind:'counts', series:observationSeries,
      help:'legacy-history', legacyPanel:'probe-history', empty:'No recorded probe counts for this period.'}
  ].map(chart => ({
    ...chart,
    series:chart.series.map(item => ({...item,
      help:chart.help + (item.help ? ' ' + item.help : ''),
      get:day => day[chart.field][item.id]})),
    // Keep delivered volume from flattening the pending-queue trends on first view.
    selected:new Set(chart.series.filter(item => chart.id !== 'transport' || item.id !== 'delivered').map(item => item.id))
  }));

  // Marker shape and line pattern identify each category even in monochrome.
  const seriesMarks = [
    { shape: 'circle', dash: '' }, { shape: 'square', dash: '' },
    { shape: 'diamond', dash: '' }, { shape: 'triangle', dash: '' },
    { shape: 'circle', dash: '5 3' }, { shape: 'square', dash: '5 3' },
    { shape: 'diamond', dash: '3 3' }, { shape: 'triangle', dash: '3 3' },
    { shape: 'diamond', dash: '7 3 2 3' }
  ];
  const markerPaths = {
    circle: 'M -2.5 0 a 2.5 2.5 0 1 0 5 0 a 2.5 2.5 0 1 0 -5 0',
    square: 'M -2.4 -2.4 h 4.8 v 4.8 h -4.8 z',
    diamond: 'M 0 -3.2 L 3.2 0 0 3.2 -3.2 0 z',
    triangle: 'M 0 -3.2 L 3.1 2.6 -3.1 2.6 z'
  };
  function makeMarker(style, x, y, color) {
    return svgNode('path', { d: markerPaths[style.shape], transform: 'translate(' + x + ' ' + y + ')', fill: color });
  }

  function niceMax(value) {
    if (value <= 0) return 1;
    const scale = 10 ** Math.floor(Math.log10(value));
    return Math.ceil(value / scale * 2) / 2 * scale;
  }

  function showEmpty(target, message) {
    target.replaceChildren(node('p', message, 'chart-empty'));
  }

  function drawChart(target, daily, series, kind) {
    if (!series.length) {
      showEmpty(target, 'Select a series below to display the graph.');
      return;
    }
    const values = series.flatMap(item => daily.map(item.get)).filter(numeric);
    if (!values.length) {
      showEmpty(target, 'No recorded measurements for this period.');
      return;
    }
    const count = ['counts','tenantCounts','intervalCounts','rollingCounts'].includes(kind), percent = kind === 'percent';
    const label = { counts:'Peak observed probes', tenantCounts:'Peak hourly tenant delivery counts', intervalCounts:'Peak historical interval and full-scan counts',
      rollingCounts:'Peak counts from rolling snapshots', queueAge:'Daily peak pending age in seconds', percent:'Failed executed checks', seconds:'Mean response time' }[kind];
    const format = count ? fmtCount : percent ? fmtPct : fmtSec;
    const width = Math.max(195, Math.round(target.getBoundingClientRect().width));
    const height = width < 380 ? 160 : 184;
    const left = 46, right = 16, top = 12, bottom = 24;
    const plotWidth = width - left - right, plotHeight = height - top - bottom;
    let max = niceMax(Math.max(...values)), intervals = 4;
    if (count) {
      const step = Math.max(1, Math.ceil(max / intervals));
      intervals = Math.ceil(max / step);
      max = intervals * step;
    }
    const x = index => left + plotWidth * (index + .5) / daily.length;
    const y = value => top + plotHeight * (1 - value / max);
    const svg = newSvg(width, height, label);
    const descId = target.id + '-description';
    const description = series.map(item => {
      const observations = daily.flatMap(day => numeric(item.get(day)) ? [shortDay(day.date) + ' ' + format(item.get(day))] : []);
      return item.label + ': ' + (observations.join(', ') || 'no measurements');
    });
    svg.append(svgNode('desc', { id: descId }, description.join('. ')));
    svg.setAttribute('aria-describedby', descId);
    for (let index = 0; index <= intervals; index++) {
      const value = max * index / intervals, yy = y(value);
      svg.append(svgNode('line', { x1: left, y1: yy, x2: width - right, y2: yy, class: 'gridline' }));
      svg.append(svgNode('text', { x: left - 5, y: yy + 4, 'text-anchor': 'end' }, Number(value.toPrecision(3)) + (percent ? '%' : '')));
    }
    const ticks = Math.min(daily.length, Math.max(2, Math.floor(plotWidth / 64)));
    for (let tick = 0; tick < ticks; tick++) {
      const index = Math.round(tick * (daily.length - 1) / (ticks - 1));
      svg.append(svgNode('text', { x: x(index), y: height - 4, 'text-anchor': 'middle' }, shortDay(daily[index].date)));
    }

    for (const item of series) {
      const color = percent ? 'var(--sk-color-status-danger-solid)' : 'var(--chart-' + item.color + ')';
      const style = seriesMarks[item.color];
      let path = '', connected = false;
      const points = svgNode('g');
      daily.forEach((day, index) => {
        const value = item.get(day);
        if (!numeric(value)) { connected = false; return; }
        let mark;
        if (percent) {
          const barWidth = plotWidth / daily.length * .65;
          mark = svgNode('rect', { x: x(index) - barWidth / 2, y: y(value), width: barWidth, height: Math.max(1, top + plotHeight - y(value)), fill: color, class: 'point' });
        } else {
          path += (connected ? ' L' : ' M') + x(index) + ' ' + y(value);
          connected = true;
          mark = makeMarker(style, x(index), y(value), color);
          mark.setAttribute('class', 'point');
        }
        withHelp(mark, item.help, false);
        mark.dataset.helpValue = shortDay(day.date) + ' · ' + item.label + ' · ' + format(value);
        mark.setAttribute('aria-label', mark.dataset.helpValue);
        points.append(mark);
      });
      if (path) svg.append(svgNode('path', { d: path, fill: 'none', stroke: color, 'stroke-width': 2, 'stroke-linejoin': 'round', 'stroke-dasharray': style.dash || 'none', 'pointer-events': 'none' }));
      svg.append(points);
    }
    target.replaceChildren(svg);
  }
  function sparkline(target, daily, category) {
    drawSparkline(target, daily.map(day => day.categories[category.id].avg), category);
  }
  function drawSparkline(target, values, category, positions) {
    target.replaceChildren();
    const samples = values.filter(numeric);
    if (!samples.length) return;
    const min = Math.min(...samples), max = Math.max(...samples);
    const color = 'var(--chart-' + category.color + ')';
    const svg = newSvg(64, 24, category.label + ' trend');
    svg.setAttribute('aria-hidden', 'true');
    let path = '';
    values.forEach((value, index) => {
      if (!numeric(value)) return;
      const x = 2 + 60 * (positions ? positions[index] : index / Math.max(1, values.length - 1));
      const y = min === max ? 12 : 21 - (value - min) / (max - min) * 18;
      const previous = numeric(values[index - 1]);
      path += (previous ? ' L' : ' M') + x + ' ' + y;
      if (!previous && !numeric(values[index + 1])) {
        svg.append(svgNode('circle', {cx:x, cy:y, r:1.8, fill:color}));
      }
    });
    svg.append(svgNode('path', {d:path, fill:'none', stroke:color, 'stroke-width':2}));
    target.append(svg);
  }
  const hourLabel = new Intl.DateTimeFormat('en-GB', {
    timeZone:settings.TimeZone || defaultZone, day:'numeric', month:'short', hour:'2-digit', minute:'2-digit',
    hourCycle:'h23', timeZoneName:'short'
  });
  const intervalLabel = new Intl.DateTimeFormat('en-GB', {
    timeZone:settings.TimeZone || defaultZone, day:'numeric', month:'short', hour:'2-digit', minute:'2-digit',
    second:'2-digit', hourCycle:'h23', timeZoneName:'short'
  });
  const deltaFormat = new Intl.NumberFormat('en-GB', {signDisplay:'exceptZero', maximumFractionDigits:2});
  const ageDeltaFormat = new Intl.NumberFormat('en-GB', {signDisplay:'exceptZero', maximumFractionDigits:1});
  function renderTenantQueue(finished, scans) {
    const box = $('tenant-queue'), reading = tenantQueueReading(latestTrace.TenantQueue, finished);
    const number = box.querySelector('.queue-count'), change = box.querySelector('.trace-change');
    const note = box.querySelector('.queue-source'), spark = box.querySelector('.spark');
    const ages = $('queue-age-metrics');
    ages.replaceChildren();
    spark.replaceChildren();
    change.textContent = '';
    if (!reading) {
      number.textContent = 'Unavailable';
      note.textContent = 'A complete 60-minute pending queue snapshot is unavailable for this run.';
      return;
    }
    const rolling = reading.scope === 'Rolling:60';
    $('tenant-queue-label').textContent = rolling ? 'Pending messages · last 60 minutes' : 'Historical full-scan pending messages';
    number.textContent = fmtCount(reading.count);
    const comparison = tenantQueueTrend(reading, scans, settings.IntervalMinutes);
    if (comparison.delta !== null) change.textContent = deltaFormat.format(comparison.delta) + (rolling ? ' vs prior 60-minute snapshot' : ' vs prior full scan');
    drawSparkline(spark, comparison.trend, queueSeries, comparison.positions);
    note.textContent = fmtCount(reading.recipients) + (reading.recipients === 1 ? ' pending recipient delivery' : ' pending recipient deliveries') +
      ' · Collected ' + intervalLabel.format(reading.collected) + (rolling
        ? ' · Receipts ' + formatTraceRange(intervalLabel, reading.start, reading.end) + '. Counts can fall as receipts leave this 60-minute window, even without delivery.'
        : ' · Historical scope: 90 UTC receipt dates.');
    note.textContent += ' Message trace may arrive late.';
    if (!rolling) return;
    note.textContent += ' Past ' + fmtCount(reading.threshold) + ' min: ' + fmtCount(reading.stuck) + ' recipient deliveries.';
    for (const series of queueAgeSeries) {
      const card = withHelp(node('div', undefined, 'trace-metric'), series.help);
      const dd = node('dd'), trend = tenantQueueTrend(reading, scans, settings.IntervalMinutes, series.id);
      const hint = reading.recipients === 0 ? 'No pending recipients' : trend.delta === null ? 'Prior age unavailable'
        : ageDeltaFormat.format(trend.delta/60) + ' min vs prior 60-minute snapshot';
      dd.append(node('strong', fmtAge(reading[series.id])), node('span', hint, 'trace-change'));
      const ageSpark = node('span', undefined, 'spark');
      ageSpark.setAttribute('aria-hidden', 'true');
      drawSparkline(ageSpark, trend.trend, series, trend.positions);
      dd.append(ageSpark);
      card.append(node('dt', series.label, 'metric-label'), dd);
      ages.append(card);
    }
  }
  function renderTraceLatest(hours = {Transport:new Map(), Quarantine:new Map()}, intervals = new Map(), queues = new Map(), rollingHistory = new Map()) {
    if (!traceVisible) return;
    const finished = timestampMillis($('checked').dateTime);
    renderTenantQueue(finished, queues);
    for (const source of Object.keys(tenantMetrics)) {
      const group = $(source.toLowerCase() + '-kpis');
      const note = group.querySelector('.trace-window');
      const metrics = group.querySelector('.transport-metrics:not(#queue-age-metrics)');
      const details = group.querySelector('.trace-facts');
      const snapshot = latestTrace[source];
      const history = hours[source];
      const interval = source === 'Transport' ? traceInterval(snapshot, finished) : null;
      const rolling = source === 'Transport' ? rollingTransport(snapshot, finished) : null;
      const start = tenantHour(snapshot, finished);
      metrics.replaceChildren();
      details.replaceChildren();
      if (!rolling && !interval && start === null) {
        let lastCollection = 0;
        for (const entry of history.values()) lastCollection = Math.max(lastCollection, entry.collected);
        if (source === 'Transport') {
          for (const entry of intervals.values()) lastCollection = Math.max(lastCollection, entry.collected);
          for (const entry of rollingHistory.values()) if (entry) lastCollection = Math.max(lastCollection, entry.collected);
        }
        note.textContent = (source === 'Transport' ? '15-minute transport snapshot unavailable.' : 'Hourly quarantine unavailable.') + (lastCollection
          ? ' Last successful collection ' + hourLabel.format(lastCollection) + '.' : '');
        continue;
      }
      let windowLabel;
      if (rolling) {
        windowLabel = 'Last 15 minutes · ' + formatTraceRange(intervalLabel, rolling.start, rolling.end);
      } else if (interval) {
        const baseline = {PreviousSuccess:'Since last successful run',FirstRun:'First run',CoverageReset:'Coverage restarted'};
        windowLabel = 'Historical interval · ' + baseline[snapshot.BaselineKind] + ' · ' + formatTraceRange(intervalLabel, interval.start, interval.end);
      } else {
        windowLabel = 'Hour ending ' + hourLabel.format(start + hourMs);
      }
      note.textContent = windowLabel + ' · ' +
        (numeric(snapshot.Total) ? fmtCount(snapshot.Total) + (snapshot.Total === 1 ? ' recipient delivery' : ' recipient deliveries') : 'Volume unavailable');
      if (rolling) note.textContent += ' · Overlapping snapshots; count decreases may mean receipts left the window. Recent traces may arrive late.';
      else if (interval) note.textContent += ' · Recent traces may arrive late.';
      else if (snapshot.Total === 0) note.textContent += ' · No traffic observed';
      for (const metric of rolling ? rollingMetrics : interval ? intervalMetrics : tenantMetrics[source]) {
        const reading = rolling ? rollingMetric(metric, rolling, rollingHistory, settings.IntervalMinutes)
          : interval ? intervalMetric(metric, interval, intervals, settings.IntervalMinutes)
          : hourlyMetric(metric, snapshot, start, history);
        const {value, delta, trend} = reading;
        const card = withHelp(node('div', undefined, 'trace-metric'), metric.help);
        const label = node('dt', metric.label, 'metric-label');
        const dd = node('dd');
        const number = numeric(value) ? (metric.unit === 'rate' ? fmtPct(value) : fmtCount(value)) : '—';
        const unit = metric.unit === 'rate' ? ' pp' : '';
        let change = rolling || interval ? reading.changeHint : 'Prior hour unavailable';
        if (delta !== null) change = deltaFormat.format(delta) + unit + (rolling ? ' vs prior 15-minute snapshot' : interval ? ' vs prior interval' : ' vs prior hour');
        else if (metric.unit === 'rate' && snapshot.Total === 0) change = 'No traced deliveries';
        else if (metric.id === 'previousPending' && snapshot.PreviousPendingAssessed !== true) {
          change = snapshot.BaselineKind === 'PreviousSuccess' ? 'Recheck unavailable' : 'No prior baseline';
        }
        dd.append(node('strong', number), node('span', change, 'trace-change'));
        const spark = node('span', undefined, 'spark');
        spark.setAttribute('aria-hidden', 'true');
        drawSparkline(spark, trend, metric, reading.positions);
        dd.append(spark);
        card.append(label, dd);
        metrics.append(card);
      }
      if (source === 'Transport') {
        const facts = [];
        if (rolling) {
          facts.push('Pending recipients in 15-minute window: ' + fmtCount(snapshot.Pending));
        } else if (interval) {
          if (numeric(snapshot.Pending)) facts.push('New pending recipients: ' + fmtCount(snapshot.Pending));
          if (snapshot.PreviousPendingAssessed === true && numeric(snapshot.PreviouslyPendingRecipients)) {
            facts.push('Earlier recipients still pending: ' + fmtCount(snapshot.PreviouslyPendingRecipients));
          }
          if (numeric(snapshot.Stuck)) {
            const scope = snapshot.PreviousPendingAssessed === true ? 'Past pending-age threshold' : 'New recipients past threshold';
            facts.push(scope + ': ' + fmtCount(snapshot.Stuck) + (snapshot.Stuck === 1 ? ' recipient delivery' : ' recipient deliveries'));
          }
        }
        if (numeric(snapshot.Failed)) facts.push(fmtCount(snapshot.Failed) + (rolling ? ' failed in 15-minute window' : interval ? ' failed in interval' : ' failed'));
        if (numeric(snapshot.OldestPendingSeconds)) facts.push('Oldest observed pending ' +
          (snapshot.OldestPendingSeconds / 60).toLocaleString('en-GB', {maximumFractionDigits:1}) + ' min');
        if (numeric(snapshot.DetailsSampled) && snapshot.DetailsSampled > 0) {
          const observations = [];
          if (numeric(snapshot.Deferred)) observations.push(fmtCount(snapshot.Deferred) + ' deferred');
          if (numeric(snapshot.ConnectorErrors)) observations.push(fmtCount(snapshot.ConnectorErrors) + ' with connector errors');
          if (observations.length) facts.push(fmtCount(snapshot.DetailsSampled) + ' sampled: ' + observations.join(', '));
        }
        if (snapshot.BaselineKind === 'CoverageReset' && Number.isFinite(timestampMillis(snapshot.GapStartUtc))) {
          facts.push('Coverage gap: ' + formatTraceRange(intervalLabel, timestampMillis(snapshot.GapStartUtc), interval.start));
        }
        details.textContent = facts.join(' · ');
      }
    }
  }
  renderTraceLatest();
  function renderSeriesLegend(target, series, selected, redraw) {
    target.replaceChildren();
    for (const item of series) {
      const button = withHelp(node('button'), item.help);
      button.type = 'button';
      button.setAttribute('aria-pressed', String(selected.has(item.id)));
      const swatch = svgNode('svg', { viewBox: '0 0 20 12', 'aria-hidden': 'true', focusable: 'false' });
      swatch.style.setProperty('--series-color', 'var(--chart-' + item.color + ')');
      const style = seriesMarks[item.color];
      swatch.append(
        svgNode('path', { d: 'M 0 6 h 20', stroke: 'currentColor', 'stroke-width': 1.8, 'stroke-dasharray': style.dash || 'none' }),
        makeMarker(style, 10, 6, 'currentColor')
      );
      button.append(swatch, document.createTextNode(item.label));
      button.addEventListener('click', () => {
        if (selected.has(item.id)) selected.delete(item.id);
        else selected.add(item.id);
        button.setAttribute('aria-pressed', String(selected.has(item.id)));
        redraw();
      });
      target.append(button);
    }
  }

  function renderGroups(summary) {
    const chart = $('group-performance');
    if (!summary.all.executed) {
      showEmpty(chart, 'No executed service checks for this period.');
      return;
    }
    chart.replaceChildren();
    for (const group of summary.groups) {
      const row = withHelp(node('div', undefined, 'performance-row'), 'group-performance');
      const label = node('div', undefined, 'performance-label');
      const track = node('div', undefined, 'progress-track');
      track.setAttribute('aria-hidden', 'true');
      label.append(node('strong', group.label));
      if (group.executed) {
        const percent = 100 * group.pass / group.executed;
        label.append(node('span', fmtPct(percent) + ' passed · ' + fmtCount(group.fail) + ' failed'));
        const fill = node('div', undefined, 'progress-fill');
        fill.style.width = percent + '%';
        track.classList.add('has-checks');
        track.append(fill);
      } else {
        label.append(node('span', 'No executed checks'));
      }
      row.append(label, track);
      chart.append(row);
    }
  }

  let dataset, publishedAt, redrawCharts;
  function render() {
    const days = Number($('range').value);
    const summary = historyFor(dataset, days, publishedAt, settings);
    renderTraceLatest(summary.hours, summary.intervals, summary.queues, summary.rolling);
    const full30 = days === 30 ? summary : historyFor(dataset, 30, publishedAt, settings);
    for (const card of document.querySelectorAll('[data-metric]')) {
      const category = categories.find(item => item.id === card.dataset.metric);
      card.querySelector('.metric-average').textContent = '30-day avg: ' + fmtSec(full30.categories[category.id].avg);
      sparkline(card.querySelector('.spark'), full30.daily, category);
    }

    let note = 'No runs have been recorded in this snapshot.';
    if (summary.runs) note = fmtCount(summary.runs) + (summary.runs === 1 ? ' recorded run · ' : ' recorded runs · ') + fmtCount(summary.all.executed) + (summary.all.executed === 1 ? ' executed check' : ' executed checks');
    else if (summary.validRuns) note = 'No recorded runs in the selected period.';
    else if (summary.invalidRuns) note = 'No usable runs in the published history.';
    if (summary.invalidRuns) note += ' · ' + fmtCount(summary.invalidRuns) + (summary.invalidRuns === 1 ? ' invalid run record omitted' : ' invalid run records omitted');
    $('history-note').textContent = note;
    if (numeric(dataset.UnreadableReports) && dataset.UnreadableReports > 0) $('history-note').textContent += ' · ' + fmtCount(dataset.UnreadableReports) + (dataset.UnreadableReports === 1 ? ' unreadable report omitted' : ' unreadable reports omitted');
    $('coverage').hidden = false;
    $('category-details').hidden = false;
    renderGroups(summary);

    // Retained trace observations remain visible if an operator disables new queries.
    const traceHistory = traceVisible || summary.groups.length > 2;
    const visibleCategories = categories.filter(item => traceHistory || !['transport', 'quarantine'].includes(item.id));
    const latencySeries = visibleCategories.map(item => ({ ...item, help:'response-history ' + item.help, get: day => day.categories[item.id].avg }));
    const failureSeries = [{ label: 'Failed tests', help:'failure-rate', color: 4, get: day => day.all.failureRate }];
    const drawLatency = () => drawChart($('latency-chart'), summary.daily, latencySeries.filter(item => selectedLatency.has(item.id)), 'seconds');
    renderSeriesLegend($('legend'), latencySeries, selectedLatency, drawLatency);
    const drawTraceCharts = traceCharts.map(chart => {
      const available = chart.series.filter(item => summary.daily.some(day => numeric(item.get(day))));
      const legacy = chart.legacyPanel ? $(chart.legacyPanel) : null;
      if (legacy) {
        legacy.hidden = !available.length && !(chart.id === 'probe' && summary.traceSample.samples);
        if (legacy.hidden) legacy.open = false;
      }
      const target = $(chart.id + '-chart');
      const redraw = () => {
        if (legacy && (legacy.hidden || !legacy.open)) return;
        if (available.length) {
          drawChart(target, summary.daily, available.filter(item => chart.selected.has(item.id)), chart.kind);
        } else {
          showEmpty(target, traceHistory ? chart.empty : 'Message trace monitoring is disabled. No trace history for this period.');
        }
      };
      renderSeriesLegend($(chart.id + '-legend'), available, chart.selected, redraw);
      return redraw;
    });
    $('transport-sample').textContent = summary.traceSample.samples
      ? 'Sampled transport latency: ' + fmtSec(summary.traceSample.avg) + ' (' + fmtCount(summary.traceSample.samples) + ' observations)' : '';
    $('failure-total').textContent = fmtPct(summary.all.failureRate);
    $('failure-hint').textContent = fmtCount(summary.all.fail) + ' failed / ' + fmtCount(summary.all.executed) + ' executed · ' + fmtCount(summary.all.skip) + ' skipped';

    redrawCharts = () => {
      drawLatency();
      drawChart($('failure-chart'), summary.daily, failureSeries, 'percent');
      for (const draw of drawTraceCharts) draw();
    };
    redrawCharts();

    $('coverage').replaceChildren();
    const runRate = counts => counts.assessed ? fmtCount(counts.nonOperational) + ' / ' + fmtCount(counts.assessed) : '—';
    const totals = [
      ['non-operational end-to-end runs', runRate(summary.endToEndRuns)],
      ['non-operational mailbox service runs', runRate(summary.serviceRuns)],
      ['interrupted runs', fmtCount(summary.interrupted)],
      ['skipped checks', fmtCount(summary.all.skip)],
      ['missing scheduled runs', summary.expected ? fmtCount(summary.missing) + ' / ' + fmtCount(summary.expected) : '—']
    ];
    for (const [label, value] of totals) {
      const span = node('span');
      span.append(node('strong', value), document.createTextNode(' ' + label));
      $('coverage').append(span);
    }
    $('coverage').append(node('p', 'Coverage uses the current schedule from the first retained run and excludes hours outside the monitoring window.', 'chart-hint'));

    $('category-rows').replaceChildren();
    for (const category of visibleCategories) {
      const value = summary.categories[category.id], row = withHelp(node('tr'), category.help + ' category-stats');
      const heading = node('th', category.label);
      heading.scope = 'row';
      const avg = numeric(value.avg) ? value.avg.toFixed(3) + ' (' + fmtCount(value.samples) + ')' : '—';
      row.append(heading, node('td', avg), node('td', fmtPct(value.failureRate)), node('td', fmtCount(value.executed)), node('td', fmtCount(value.skip)));
      $('category-rows').append(row);
    }
  }

  let pendingResize;
  function scheduleChartResize() {
    if (!redrawCharts || pendingResize || $('monitoring-history').hidden) return;
    pendingResize = requestAnimationFrame(() => {
      pendingResize = null;
      if (redrawCharts && !$('monitoring-history').hidden) redrawCharts();
    });
  }
  window.addEventListener('resize', scheduleChartResize);
  $('probe-history').addEventListener('toggle', scheduleChartResize);
  $('interval-history').addEventListener('toggle', scheduleChartResize);
  window.addEventListener('beforeprint', () => { if (redrawCharts && !$('monitoring-history').hidden) redrawCharts(); });
  window.addEventListener('afterprint', scheduleChartResize);

  function historyUnavailable(note, message) {
    $('history-note').textContent = note;
    $('probe-history').hidden = true;
    $('interval-history').hidden = true;
    for (const chart of traceCharts) $(chart.id + '-legend').replaceChildren();
    for (const id of ['group-performance', 'latency-chart', 'failure-chart', 'transport-chart', 'queue-age-chart', 'hourly-chart']) {
      showEmpty($(id), message);
    }
  }

  function renderPeriod() {
    try {
      render();
    } catch (error) {
      redrawCharts = undefined;
      historyUnavailable('The dashboard could not draw the published history. Check the browser console for details.', 'Chart rendering failed.');
      console.error('MailFlow chart rendering failed.', error);
    }
  }

  function initFailureLog() {
    const {entries, validRuns} = failureHistory(dataset.Runs, publishedAt);
    const note = $('failure-log-note');
    if (!entries.length) {
      note.textContent = !dataset.Runs.length ? 'No monitoring runs have been recorded.'
        : validRuns ? 'No failed tests in the retained history.' : 'No readable monitoring runs.';
      return;
    }
    const labels = new Map(Array.from(document.querySelectorAll('#test-help [data-check]'),
      term => [term.dataset.check, term.textContent]));
    const previous = $('failure-log-previous'), next = $('failure-log-next');
    // Keep the operator's place when the dashboard refreshes automatically.
    const storageKey = 'mailflow-failures-page:' + location.pathname;
    let currentPage = 1;
    try { currentPage = Number(sessionStorage.getItem(storageKey)) || 1; } catch {}
    function displayPage(requestedPage) {
      const slice = failurePage(entries, requestedPage);
      currentPage = slice.page;
      const rows = document.createDocumentFragment();
      for (const entry of slice.entries) {
        const clock = localClock(new Date(entry.time), settings.TimeZone || defaultZone);
        const row = node('tr');
        row.append(node('td', clock.key), node('td', clock.time), withHelp(node('td', labels.get(entry.key)), 'check-' + entry.key));
        rows.append(row);
      }
      $('failure-log-rows').replaceChildren(rows);
      previous.disabled = currentPage === 1;
      next.disabled = currentPage === slice.pages;
      $('failure-log-page').textContent = `Page ${currentPage} of ${slice.pages}`;
      $('failure-log-pages').hidden = slice.pages < 2;
      try { sessionStorage.setItem(storageKey, String(currentPage)); } catch {}
    }
    previous.addEventListener('click', () => displayPage(currentPage - 1));
    next.addEventListener('click', () => displayPage(currentPage + 1));
    displayPage(currentPage);
    note.hidden = true;
    $('failure-log-table').hidden = false;
  }

  function snapshotUnavailable(note, message) {
    $('failure-log-note').textContent = message;
    historyUnavailable(note, message);
  }

  function load() {
    if (!settings.StatisticsEnabled) {
      snapshotUnavailable('Historical statistics are disabled in configuration.', 'Statistics collection is disabled.');
      return;
    }
    try {
      dataset = JSON.parse($('dashboard-history').textContent);
    } catch (error) {
      snapshotUnavailable('The embedded monitoring history could not be read. Check the published stats.json for comparison.', 'Invalid embedded history.');
      console.error('MailFlow history parsing failed.', error.name);
      return;
    }
    if (dataset?.SchemaVersion !== 1 || typeof dataset.Enabled !== 'boolean' || !Array.isArray(dataset.Runs)) {
      snapshotUnavailable('The published monitoring history has an unsupported format. Check the installed publisher and dashboard versions.', 'Unsupported history format.');
      return;
    }
    if (!dataset.Enabled) {
      snapshotUnavailable('Historical statistics were disabled when this snapshot was published.', 'Statistics collection was disabled.');
      return;
    }
    publishedAt = new Date(timestampMillis(dataset.GeneratedUtc));
    if (!Number.isFinite(publishedAt.getTime())) {
      snapshotUnavailable('The published monitoring history has an invalid generation timestamp.', 'Invalid history timestamp.');
      return;
    }
    try {
      initFailureLog();
    } catch (error) {
      $('failure-log-note').textContent = 'Failed test history could not be displayed.';
      console.error('MailFlow failed test history rendering failed.', error);
    }
    $('range').disabled = false;
    $('range').addEventListener('change', renderPeriod);
    renderPeriod();
  }
  enableDashboardTabs($('dashboard-tabs'), document, window, panel => {
    if (panel === 'monitoring-history') scheduleChartResize();
  });
  if (!preview && Number(settings.RefreshSeconds) > 0) {
    window.setTimeout(() => window.location.reload(), Number(settings.RefreshSeconds) * 1000);
  }
  enableHelpBubbles(document, window);
  for (const row of document.querySelectorAll('#service-checks tr[data-check]')) {
    withHelp(row, 'check-' + row.dataset.check);
    withHelp(row.lastElementChild, 'duration', false);
  }
  withHelp($('coverage'), 'coverage');
  withHelp($('probe-history').querySelector('summary'), 'legacy-history');
  withHelp($('category-details').querySelector('summary'), 'category-stats');
  const dnsBlock = $('dns-latest');
  if (dnsBlock) {
    try {
      const refreshDns = enableDnsPanel($('dns-monitoring'), JSON.parse(dnsBlock.textContent), window, now);
      if (refreshDns && !preview) window.setInterval(refreshDns, 1000);
    } catch (error) {
      enableDnsPanel($('dns-monitoring'), {Enabled:true}, window, now);
      console.error('MailFlow DNS display could not be initialized.', error.name);
    }
  }
  load();
})(typeof globalThis==='undefined'?this:globalThis);
