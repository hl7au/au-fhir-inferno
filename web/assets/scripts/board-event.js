/* Results board event pages: the event board, registration, submission and the interop
 * exchange. As in board.js, every piece of server data is set with textContent or as an
 * attribute built here from a validated ID; nothing is inserted as HTML. The team token is
 * read from its input when it is used and is never written to localStorage, sessionStorage
 * or a cookie. */
(function () {
  'use strict';

  const $ = (id) => document.getElementById(id);
  const page = document.querySelector('[data-board-page]')?.dataset.boardPage;
  const EVENT_ID = /^[a-z0-9-]{1,64}$/;
  const PUBLIC_ID = /^[A-Za-z0-9]{22}$/;
  const SESSION_ID = /^[A-Za-z0-9_-]{1,100}$/;

  // The session ID arrives in the URL fragment (#session=<id>), which the browser never
  // sends to a server. It is read into memory here, when the script first runs, and the
  // fragment is removed from the address bar and history before this page makes any
  // request. A ?session= query (the old link form) is removed too, and not used.
  const linkedSession = (() => {
    const fragment = new URLSearchParams(location.hash.slice(1));
    const value = fragment.get('session');
    const search = new URLSearchParams(location.search);
    if (fragment.has('session') || search.has('session')) {
      search.delete('session');
      const rest = search.toString();
      history.replaceState(null, '', location.pathname + (rest ? '?' + rest : ''));
    }
    return typeof value === 'string' && SESSION_ID.test(value) ? value : '';
  })();
  const query = new URLSearchParams(location.search);
  const TOKEN = /^[A-Za-z0-9_-]{43}$/;
  const MAX_SCREENSHOT = 1500000;
  const OUTCOME_LABELS = { loaded: 'Loaded', loaded_with_issues: 'Loaded with issues', failed_to_load: 'Failed to load' };
  const STATE_LABELS = {
    scored: 'Scored', failed: 'Failed (0 points)', not_validated: 'Not validated (0 points)', unscored_retry: 'Unscored, retry'
  };

  function el(tag, text, className) {
    const node = document.createElement(tag);
    if (text !== undefined && text !== null) node.textContent = String(text);
    if (className) node.className = className;
    return node;
  }

  function link(text, href) {
    const node = el('a', text);
    node.href = href;
    return node;
  }

  function show(id, visible = true) {
    $(id).hidden = !visible;
  }

  function str(value) {
    return typeof value === 'string' ? value : '';
  }

  function num(value) {
    return Number.isInteger(value) && value >= 0 ? value : 0;
  }

  function when(iso) {
    const parsed = typeof iso === 'string' ? new Date(iso) : null;
    if (!parsed || Number.isNaN(parsed.getTime())) return '';
    return parsed.toLocaleString('en-AU', {
      day: 'numeric', month: 'short', year: 'numeric', hour: 'numeric', minute: '2-digit',
      timeZone: 'Australia/Sydney', timeZoneName: 'short'
    });
  }

  async function getJson(url, options = {}) {
    const response = await fetch(url, { credentials: 'same-origin', ...options });
    let data = null;
    try {
      data = await response.json();
    } catch (_error) {
      data = null;
    }
    return { ok: response.ok, status: response.status, data };
  }

  function postJson(url, body, token) {
    const headers = { 'Content-Type': 'application/json' };
    if (token) headers.Authorization = 'Bearer ' + token;
    return getJson(url, { method: 'POST', headers, body: JSON.stringify(body) });
  }

  function fail(message) {
    const node = $('board-error');
    if (!node) return;
    node.textContent = message;
    node.hidden = false;
  }

  async function boardConfig() {
    try {
      const { ok, data } = await getJson('/board/api/config');
      if (ok && data && data.enabled === true) return data;
    } catch (_error) {
      // Treated as not enabled.
    }
    show('board-disabled');
    return null;
  }

  function eventId() {
    const id = str(query.get('id'));
    return EVENT_ID.test(id) ? id : null;
  }

  function api(id, rest = '') {
    return '/board/api/events/' + encodeURIComponent(id) + rest;
  }

  function teamName(team) {
    if (!team || team.listed !== true) return 'Unlisted team';
    return [str(team.name), str(team.product)].filter(Boolean).join(', ');
  }

  function teamCell(team) {
    const cell = el('td', teamName(team));
    if (team?.synthetic === true) {
      cell.append(document.createElement('br'), el('span', 'Synthetic demo data', 'board-tag board-tag-demo'));
    }
    return cell;
  }

  function banner(event) {
    const node = $('event-banner');
    const texts = {
      practice: `Practice. Scores, shared documents and reports are wiped every day at the time practice ends, ` +
        `and practice ends for good on ${when(event.practiceEnds)}. Practice scores do not count in the event.`,
      live: `Live. Submissions are open until ${when(event.endsAt)}.`,
      ended: `Ended on ${when(event.endsAt)}. The leaderboard is final.`,
      archived: 'Archived. This event is read-only.',
      upcoming: `Upcoming. Submissions open on ${when(event.startsAt)}.`
    };
    node.textContent = texts[event.state] || '';
    node.className = `board-banner board-banner-${EVENT_ID.test(str(event.state)) ? event.state : 'ended'}`;
  }

  // Loads the event and fills the shared page furniture. Returns the event or null.
  async function loadEvent() {
    const id = eventId();
    if (!id) {
      fail('Choose an event from the results board page.');
      return null;
    }
    const { ok, status, data } = await getJson(api(id));
    if (!ok || !data) {
      fail(status === 404 ? 'There is no event with this reference.' : 'This event could not be loaded. Please try again later.');
      return null;
    }
    const crumb = $('event-crumb');
    crumb.textContent = str(data.name);
    if (crumb.tagName === 'A') crumb.href = '/board/event/?id=' + encodeURIComponent(id);
    if (page === 'event') {
      $('event-title').textContent = str(data.name);
      document.title = `Results board: ${str(data.name)}`;
    } else {
      document.title = `${$('event-title').textContent}: ${str(data.name)}`;
    }
    banner(data);
    return data;
  }

  // ---- /board/event/?id= ----

  function breakdownList(row) {
    const list = el('ul', null, 'board-breakdown');
    const b = row.breakdown;
    if (!b || row.score === null || row.score === undefined) {
      list.append(el('li', 'No scored attempt yet'));
      return list;
    }
    list.append(el('li', `Base ${num(b.base)}`));
    if (b.sections) {
      list.append(el('li', `Sections: ${num(b.sections.count)} populated, ${num(b.sections.points)} points (cap ${num(b.sections.cap)})`));
    }
    if (b.mustSupport) {
      list.append(el('li', `Must-support: ${num(b.mustSupport.passedWithData)} of ${num(b.mustSupport.total)} kit tests, ` +
        `${num(b.mustSupport.points)} of ${num(b.mustSupport.max)} points`));
    }
    return list;
  }

  async function eventPage() {
    const event = await loadEvent();
    if (!event) return;
    $('event-game').textContent = str(event.game);
    $('event-description').textContent = str(event.description);
    $('event-window').textContent = `Event window ${when(event.startsAt)} to ${when(event.endsAt)}. ` +
      `Accepted suites: ${(Array.isArray(event.suites) ? event.suites : []).join(', ')}.`;
    $('event-join-link').href = '/board/event/join/?id=' + encodeURIComponent(event.id);
    $('event-exchange-link').href = '/board/event/exchange/?id=' + encodeURIComponent(event.id);
    show('event-join-link', event.registrationOpen === true);
    const rules = $('event-rules');
    (Array.isArray(event.rules) ? event.rules : []).forEach((rule) => rules.append(el('li', str(rule))));
    $('event-ms-measure').textContent = `Must-support measure: ${str(event.mustSupportMeasure)}`;

    const { ok, data } = await getJson(api(event.id, '/leaderboard'));
    if (!ok || !Array.isArray(data?.teams)) return fail('The leaderboard could not be loaded. Please try again later.');
    $('event-board-title').textContent = data.board === 'practice' ? 'Practice leaderboard' : 'Leaderboard';
    const body = $('event-leaderboard').querySelector('tbody');
    data.teams.forEach((row) => {
      const tr = document.createElement('tr');
      tr.append(el('td', Number.isInteger(row.rank) ? row.rank : 'Not ranked', 'board-num board-rank'));
      tr.append(teamCell(row.team));
      tr.append(el('td', Number.isInteger(row.score) ? row.score : '', 'board-num'));
      const breakdown = el('td');
      breakdown.append(breakdownList(row));
      tr.append(breakdown);
      tr.append(el('td', str(row.pathLabel)));
      const attempts = el('td', num(row.attempts), 'board-num');
      if (row.latestUnscored === true) {
        attempts.append(document.createElement('br'), el('span', 'Latest attempt unscored, retry', 'board-tag'));
      }
      tr.append(attempts);
      tr.append(el('td', when(row.reachedAt)));
      tr.append(el('td', row.kit ? `${str(row.kit.name)} ${str(row.kit.version)}, AU PS ${str(row.igVersion)}` : ''));
      body.append(tr);
    });
    show('event-leaderboard', body.children.length > 0);
    show('event-empty', body.children.length === 0);
    if (num(data.unlistedTeams) > 0) {
      $('event-unlisted').textContent = `${num(data.unlistedTeams)} more registered team(s) chose not to be listed.`;
      show('event-unlisted');
    }
  }

  // ---- /board/event/join/?id= ----

  async function joinPage() {
    const event = await loadEvent();
    if (!event) return;
    show('join-code-wrap', event.registrationCodeRequired === true);
    $('join-event-link').href = '/board/event/?id=' + encodeURIComponent(event.id);
    if (event.registrationOpen !== true) {
      $('join-status').textContent = 'Registration is not open for this event.';
    }
    $('join-form').addEventListener('submit', async (submitEvent) => {
      submitEvent.preventDefault();
      const status = $('join-status');
      if (!$('join-consent-game').checked || !$('join-consent-data').checked) {
        status.textContent = 'Confirm both statements to register.';
        return;
      }
      const body = {
        organisation: $('join-organisation').value.trim(),
        product: $('join-product').value.trim(),
        listed: document.querySelector('input[name="join-listed"]:checked')?.value === 'yes',
        consent: { notCertification: true, testDataOnly: true }
      };
      if (event.registrationCodeRequired === true) body.registrationCode = $('join-code').value;
      const button = submitEvent.submitter || $('join-form').querySelector('button[type=submit]');
      button.disabled = true;
      status.textContent = 'Registering…';
      try {
        const { ok, data } = await postJson(api(event.id, '/teams'), body);
        if (!ok || !TOKEN.test(str(data?.teamToken))) throw new Error(data?.error || 'The team could not be registered.');
        $('join-token').textContent = data.teamToken;
        $('join-code').value = '';
        show('join-form', false);
        show('join-done');
        $('join-done').scrollIntoView({ block: 'start' });
      } catch (error) {
        status.textContent = error.message || 'The team could not be registered. Please try again.';
      } finally {
        button.disabled = false;
      }
    });
    $('join-copy').addEventListener('click', async () => {
      try {
        await navigator.clipboard.writeText($('join-token').textContent);
        $('join-copy-status').textContent = 'Copied.';
      } catch (_error) {
        $('join-copy-status').textContent = 'Copy failed. Select the token and copy it.';
      }
    });
  }

  // ---- /board/event/submit/?id=#session= ----

  function fact(list, term, value) {
    if (!value && value !== 0) return;
    list.append(el('dt', term), el('dd', value));
  }

  async function submitPage() {
    const event = await loadEvent();
    if (!event) return;
    $('submit-event-link').href = '/board/event/?id=' + encodeURIComponent(event.id);
    if (linkedSession) $('submit-session').value = linkedSession;
    if (event.submissionsOpen !== true) $('submit-status').textContent = 'Submissions are not open for this event just now.';

    $('submit-form').addEventListener('submit', async (submitEvent) => {
      submitEvent.preventDefault();
      const status = $('submit-status');
      const session = $('submit-session').value.trim();
      const token = $('submit-token').value.trim();
      const share = $('submit-share').checked;
      if (!SESSION_ID.test(session)) {
        status.textContent = 'A session ID contains only letters, numbers, hyphens and underscores.';
        return;
      }
      if (!TOKEN.test(token)) {
        status.textContent = 'Enter the 43-character team token you were given at registration.';
        return;
      }
      if (share && !$('submit-synthetic').checked) {
        status.textContent = 'To share the document, confirm that it contains synthetic data only.';
        return;
      }
      const button = submitEvent.submitter || $('submit-form').querySelector('button[type=submit]');
      button.disabled = true;
      status.textContent = 'Reading the session and scoring it…';
      try {
        const { ok, data } = await postJson(api(event.id, '/submissions'),
          { sessionId: session, shareDocument: share, syntheticDataOnly: $('submit-synthetic').checked }, token);
        if (!ok || !data?.attempt) throw new Error(data?.error || 'The session could not be submitted.');
        // The session ID has done its job; drop it from the page.
        $('submit-session').value = '';
        status.textContent = '';
        renderResult(data);
      } catch (error) {
        status.textContent = error.message || 'The session could not be submitted. Please try again.';
      } finally {
        button.disabled = false;
      }
    });
  }

  function renderResult(data) {
    const attempt = data.attempt;
    $('submit-state').textContent = `${STATE_LABELS[attempt.state] || ''}. ${str(attempt.explanation)}`;
    const facts = $('submit-facts');
    facts.replaceChildren();
    fact(facts, 'Score', Number.isInteger(attempt.score) ? attempt.score : '');
    fact(facts, 'Path', str(attempt.pathLabel));
    fact(facts, 'Board', attempt.practice ? 'Practice (wiped daily, does not count in the event)' : 'Event');
    fact(facts, 'Test suite', `${str(attempt.suite?.title)} (${str(attempt.suite?.id)})`);
    fact(facts, 'Test kit', `${str(attempt.kit?.name)} ${str(attempt.kit?.version)}`);
    fact(facts, 'Inferno', str(attempt.infernoCoreVersion));
    fact(facts, 'Validator', str(attempt.validator) || 'Not recorded');
    fact(facts, 'Evidence digest', str(attempt.evidenceDigest));

    const list = $('submit-breakdown');
    list.replaceChildren();
    const b = attempt.breakdown || {};
    if (attempt.state === 'scored') {
      list.append(el('li', `Base: ${num(b.base)} (${str(attempt.pathLabel)})`));
      list.append(el('li', `Sections: ${num(b.sections?.count)} distinct populated sections, ${num(b.sections?.points)} points ` +
        `(${num(b.sections?.perSection)} each, cap ${num(b.sections?.cap)})`));
      const known = Array.isArray(b.sections?.known) ? b.sections.known.map((section) => str(section.name)) : [];
      if (known.length) list.append(el('li', `Sections recognised: ${known.join(', ')}${num(b.sections?.other) ? `, and ${num(b.sections.other)} other` : ''}`));
      list.append(el('li', `Must-support: ${num(b.mustSupport?.passedWithData)} of ${num(b.mustSupport?.total)} kit tests passed with ` +
        `every element present, ${num(b.mustSupport?.points)} of ${num(b.mustSupport?.max)} points`));
      list.append(el('li', `Total: ${num(b.total)}`));
    }
    const counts = b.counts || {};
    list.append(el('li', `Required tests in this path: ${num(counts.pass)} pass, ${num(counts.fail)} fail, ${num(counts.error)} error, ` +
      `${num(counts.skip)} skip, ${num(counts.omit)} omit, ${num(counts.not_run)} not run`));
    (Array.isArray(b.paths) ? b.paths : []).forEach((path) => list.append(el('li', `Path ${str(path.path)}: ${str(path.outcome)}`)));

    const standing = data.standing;
    $('submit-standing').textContent = standing && Number.isInteger(standing.score)
      ? `Your standing: ${standing.score} points${Number.isInteger(standing.rank) ? `, rank ${standing.rank}` : standing.listed ? '' : ' (unlisted, so not shown on the public board)'}.`
      : 'You have no scored attempt yet.';
    const doc = data.document || {};
    $('submit-document').textContent = doc.requested
      ? (doc.shared ? 'Your document is now in the interop exchange.' : `Your document was not shared: ${str(doc.note)}`)
      : 'Your document was not shared (you did not choose to share it).';
    show('submit-form', true);
    show('submit-result');
    $('submit-result').scrollIntoView({ block: 'start' });
  }

  // ---- /board/event/exchange/?id= ----

  function exchangeToken() {
    const token = $('exchange-token').value.trim();
    return TOKEN.test(token) ? token : null;
  }

  async function download(documentId, status) {
    const token = exchangeToken();
    if (!token) {
      status.textContent = 'Enter your team token above to download shared documents.';
      return;
    }
    status.textContent = 'Downloading…';
    try {
      const response = await fetch('/board/fhir/Bundle/' + encodeURIComponent(documentId), {
        credentials: 'same-origin', headers: { Authorization: 'Bearer ' + token }
      });
      if (!response.ok) throw new Error(response.status === 403 ? 'That team token is not registered for this event.' : 'The document could not be downloaded.');
      const url = URL.createObjectURL(new Blob([await response.text()], { type: 'application/fhir+json' }));
      const anchor = link('', url);
      anchor.download = `exchange-document-${documentId}.json`;
      document.body.append(anchor);
      anchor.click();
      anchor.remove();
      setTimeout(() => URL.revokeObjectURL(url), 1000);
      status.textContent = '';
    } catch (error) {
      status.textContent = error.message;
    }
  }

  function reportItem(report) {
    const item = el('div', null, 'board-report');
    item.append(el('p', `${teamName(report.team)}: ${OUTCOME_LABELS[report.outcome] || ''}, ${when(report.createdAt)}`));
    if (str(report.note)) item.append(el('p', str(report.note)));
    if (report.screenshot && PUBLIC_ID.test(str(report.id))) {
      const src = `/board/api/events/${encodeURIComponent(eventId())}/reports/${encodeURIComponent(report.id)}/screenshot`;
      const image = el('img');
      image.src = src;
      image.alt = `Screenshot reported by ${teamName(report.team)}`;
      image.loading = 'lazy';
      const anchor = link('', src);
      anchor.append(image);
      const thumbs = el('div', null, 'board-thumbs');
      thumbs.append(anchor);
      item.append(thumbs);
    }
    item.append(el('p', `Report reference: ${str(report.id)}`, 'board-hint'));
    return item;
  }

  async function exchangePage() {
    const event = await loadEvent();
    if (!event) return;
    $('exchange-token-form').addEventListener('submit', (submitEvent) => submitEvent.preventDefault());
    const { ok, data } = await getJson(api(event.id, '/exchange'));
    if (!ok || !Array.isArray(data?.documents)) return fail('The exchange could not be loaded. Please try again later.');
    $('exchange-note').textContent = str(data.exchangeNote);
    const container = $('exchange-documents');
    const select = $('report-document');
    for (const doc of data.documents) {
      if (!PUBLIC_ID.test(str(doc.id))) continue;
      const card = el('section', null, 'board-card');
      card.append(el('h2', teamName(doc.team)));
      if (doc.team?.synthetic === true) {
        const tag = el('p');
        tag.append(el('span', 'Synthetic demo data', 'board-tag board-tag-demo'));
        card.append(tag);
      }
      const sections = doc.sections || {};
      const names = Array.isArray(sections.known) ? sections.known.map((section) => str(section.name)) : [];
      card.append(el('p', `${num(sections.count)} populated sections${names.length ? `: ${names.join(', ')}` : ''}` +
        `${num(sections.other) ? `, and ${num(sections.other)} other` : ''}. ${Math.ceil(num(doc.sizeBytes) / 1024)} KB, ` +
        `shared ${when(doc.sharedAt)}.`));
      const actions = el('div', null, 'board-actions');
      const button = el('button', 'Download the document', 'btn btn-secondary');
      button.type = 'button';
      const status = el('p');
      status.setAttribute('role', 'status');
      button.addEventListener('click', () => download(doc.id, status));
      actions.append(button);
      card.append(actions, status);
      card.append(el('h3', `Reports (${num(doc.reportCount)})`));
      const reports = await getJson(api(event.id, '/reports?document=' + encodeURIComponent(doc.id)));
      const rows = reports.ok && Array.isArray(reports.data?.reports) ? reports.data.reports : [];
      if (!rows.length) card.append(el('p', 'No reports yet.', 'board-muted'));
      rows.forEach((report) => card.append(reportItem(report)));
      container.append(card);
      const option = el('option', teamName(doc.team));
      option.value = doc.id;
      select.append(option);
    }
    show('exchange-empty', container.children.length === 0);
    show('report-form', event.submissionsOpen === true && container.children.length > 0);
    show('report-delete-form', event.state !== 'archived');
    show('unshare-form', event.state !== 'archived');

    $('report-form').addEventListener('submit', (submitEvent) => sendReport(submitEvent, event));
    $('report-delete-form').addEventListener('submit', (submitEvent) => deleteReport(submitEvent, event));
    $('unshare-form').addEventListener('submit', (submitEvent) => unshareDocument(submitEvent, event));
  }

  function readImage(file) {
    return new Promise((resolve, reject) => {
      const reader = new FileReader();
      reader.onload = () => resolve(String(reader.result));
      reader.onerror = () => reject(new Error('The screenshot could not be read.'));
      reader.readAsDataURL(file);
    });
  }

  async function sendReport(submitEvent, event) {
    submitEvent.preventDefault();
    const status = $('report-status');
    const token = exchangeToken();
    if (!token) {
      status.textContent = 'Enter your team token at the top of the page.';
      return;
    }
    if (!$('report-consent').checked) {
      status.textContent = 'Confirm that your note and screenshot will be public.';
      return;
    }
    const body = {
      documentId: $('report-document').value, outcome: $('report-outcome').value,
      note: $('report-note').value.trim(), consent: { publicReport: true }
    };
    const file = $('report-screenshot').files?.[0];
    if (file) {
      if (!['image/png', 'image/jpeg'].includes(file.type) || file.size > MAX_SCREENSHOT) {
        status.textContent = 'The screenshot must be a PNG or JPEG of at most 1.5 MB.';
        return;
      }
      body.screenshot = await readImage(file);
    }
    const button = submitEvent.submitter || $('report-form').querySelector('button[type=submit]');
    button.disabled = true;
    status.textContent = 'Sending…';
    try {
      const { ok, data } = await postJson(api(event.id, '/reports'), body, token);
      if (!ok || !data?.report) throw new Error(data?.error || 'The report could not be sent.');
      location.reload();
    } catch (error) {
      status.textContent = error.message || 'The report could not be sent. Please try again.';
    } finally {
      button.disabled = false;
    }
  }

  async function deleteReport(submitEvent, event) {
    submitEvent.preventDefault();
    const status = $('report-delete-status');
    const id = $('report-delete-id').value.trim();
    const token = exchangeToken();
    if (!PUBLIC_ID.test(id)) {
      status.textContent = 'A report reference is 22 letters and digits.';
      return;
    }
    if (!token) {
      status.textContent = 'Enter your team token at the top of the page.';
      return;
    }
    status.textContent = 'Deleting…';
    try {
      const { ok, data } = await getJson(api(event.id, '/reports/' + encodeURIComponent(id)), {
        method: 'DELETE', headers: { Authorization: 'Bearer ' + token }
      });
      if (!ok) throw new Error(data?.error || 'The report could not be deleted.');
      location.reload();
    } catch (error) {
      status.textContent = error.message || 'The report could not be deleted. Please try again.';
    }
  }

  // The team's own shared document is found from its token, then deleted.
  async function unshareDocument(submitEvent, event) {
    submitEvent.preventDefault();
    const status = $('unshare-status');
    const token = exchangeToken();
    if (!token) {
      status.textContent = 'Enter your team token at the top of the page.';
      return;
    }
    status.textContent = 'Unsharing…';
    const headers = { Authorization: 'Bearer ' + token };
    try {
      const team = await getJson(api(event.id, '/team'), { headers });
      if (!team.ok) throw new Error(team.data?.error || 'That team token is not registered for this event.');
      const id = str(team.data?.document?.id);
      if (!PUBLIC_ID.test(id)) throw new Error('Your team has no shared document in this event.');
      const { ok, data } = await getJson(api(event.id, '/documents/' + encodeURIComponent(id)), { method: 'DELETE', headers });
      if (!ok) throw new Error(data?.error || 'The document could not be unshared.');
      location.reload();
    } catch (error) {
      status.textContent = error.message || 'The document could not be unshared. Please try again.';
    }
  }

  async function start() {
    const config = await boardConfig();
    if (!config) return;
    show('board-content');
    try {
      if (page === 'event') await eventPage();
      else if (page === 'event-join') await joinPage();
      else if (page === 'event-submit') await submitPage();
      else if (page === 'event-exchange') await exchangePage();
    } catch (_error) {
      fail('The results board is unavailable just now. Please try again later.');
    }
  }

  start();
})();
