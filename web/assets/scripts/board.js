/* Results board pages. Every piece of server data is set with textContent or as an
 * attribute built here from a validated ID; nothing is inserted as HTML. */
(function () {
  'use strict';

  const $ = (id) => document.getElementById(id);
  const page = document.querySelector('[data-board-page]')?.dataset.boardPage;
  const ENTRY_ID = /^[A-Za-z0-9]{22}$/;
  const SUITE_ID = /^[a-z0-9_]{1,100}$/;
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
  const OUTCOMES = ['pass', 'fail', 'error', 'skip', 'omit', 'not_run'];
  const OUTCOME_LABELS = { pass: 'Pass', fail: 'Fail', error: 'Error', skip: 'Skip', omit: 'Omit', not_run: 'Not run' };
  const IDENTITY_LABELS = {
    self_declared: 'Self-declared',
    endpoint_verified: 'Endpoint verified',
    organisation_verified: 'Organisation verified'
  };
  const SCOPE_LABELS = { full_suite: 'Full suite', partial: 'Partial run' };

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

  function date(iso) {
    const parsed = typeof iso === 'string' ? new Date(iso) : null;
    if (!parsed || Number.isNaN(parsed.getTime())) return '';
    return parsed.toLocaleDateString('en-AU', { day: 'numeric', month: 'short', year: 'numeric', timeZone: 'UTC' });
  }

  function countsText(counts) {
    return OUTCOMES.map((outcome) => `${num(counts?.[outcome])} ${OUTCOME_LABELS[outcome].toLowerCase()}`).join(', ');
  }

  function countCells(row, counts) {
    OUTCOMES.forEach((outcome) => row.append(el('td', num(counts?.[outcome]), 'board-num')));
  }

  function entryHref(id) {
    return '/board/entry/?id=' + encodeURIComponent(id);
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

  function fail(message) {
    const node = $('board-error');
    if (!node) return;
    node.textContent = message;
    node.hidden = false;
  }

  // The board is off unless its config endpoint answers enabled: true. With the feature
  // off the middleware passes the path through, so a 404 or non-JSON means "not here".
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

  function publisherCells(row, publisher) {
    const organisation = el('td', str(publisher?.organisation));
    if (publisher?.synthetic === true) {
      organisation.append(document.createElement('br'), el('span', 'Synthetic demo data', 'board-tag board-tag-demo'));
    }
    row.append(organisation);
    row.append(el('td', [str(publisher?.product), str(publisher?.productVersion)].filter(Boolean).join(' ')));
    row.append(el('td', IDENTITY_LABELS[publisher?.verificationLevel] || 'Self-declared'));
  }

  // ---- /board/ ----
  async function home(config) {
    show('board-paused', config.paused === true);
    const { ok, data } = await getJson('/board/api/boards');
    if (!ok || !Array.isArray(data?.boards)) return fail('The boards could not be loaded. Please try again later.');
    const body = $('board-list').querySelector('tbody');
    data.boards.forEach((board) => {
      if (!SUITE_ID.test(str(board.suiteId))) return;
      const row = document.createElement('tr');
      row.append(el('td', `${str(board.igShortName)} ${str(board.igVersion)}`));
      row.append(el('td', str(board.suiteTitle)));
      row.append(el('td', num(board.entryCount), 'board-num'));
      row.append(el('td', num(board.fullSuiteCount), 'board-num'));
      const cell = el('td');
      cell.append(link('View board', '/board/suite/?id=' + encodeURIComponent(board.suiteId)));
      row.append(cell);
      body.append(row);
    });
    show('board-list', body.children.length > 0);
    show('board-empty', body.children.length === 0);
    await eventList();
  }

  const EVENT_STATE_LABELS = { upcoming: 'Upcoming', practice: 'Practice', live: 'Live', ended: 'Ended', archived: 'Archived' };

  async function eventList() {
    const list = $('board-events');
    if (!list) return;
    const { ok, data } = await getJson('/board/api/events');
    const events = ok && Array.isArray(data?.events) ? data.events : [];
    events.forEach((event) => {
      if (!/^[a-z0-9-]{1,64}$/.test(str(event.id))) return;
      const item = el('li');
      item.append(link(str(event.name), '/board/event/?id=' + encodeURIComponent(event.id)));
      item.append(document.createTextNode(` (${EVENT_STATE_LABELS[event.state] || ''}, ${date(event.startsAt)} to ${date(event.endsAt)})`));
      list.append(item);
    });
    show('board-events-empty', list.children.length === 0);
  }

  // ---- /board/suite/?id= ----
  async function suite(config) {
    const suiteId = str(query.get('id'));
    if (!SUITE_ID.test(suiteId)) return fail('Choose a board from the results board page.');
    const { ok, data } = await getJson('/board/api/boards/' + encodeURIComponent(suiteId));
    if (!ok || !Array.isArray(data?.entries)) return fail('This board could not be loaded. Please try again later.');
    if (typeof data.notRanked === 'string') $('board-not-ranked').textContent = data.notRanked;
    const info = data.suite;
    const title = info ? `${str(info.igShortName)} ${str(info.igVersion)}` : suiteId;
    $('board-title').textContent = `Results board: ${title}`;
    $('board-crumb').textContent = title;
    document.title = `Results board: ${title}`;
    $('board-suite-line').textContent = info
      ? `Systems tested with the ${str(info.title)} suite (${str(info.igPackage)} ${str(info.igVersion)}).`
      : 'No live entries for this suite.';
    const body = $('board-entries').querySelector('tbody');
    data.entries.forEach((entry) => {
      if (!ENTRY_ID.test(str(entry.id))) return;
      const row = document.createElement('tr');
      publisherCells(row, entry.publisher);
      row.append(el('td', SCOPE_LABELS[entry.scope] || ''));
      row.append(el('td', countsText(entry.totals?.required)));
      row.append(el('td', `${str(entry.kit?.name)} ${str(entry.kit?.version)}`));
      row.append(el('td', date(entry.runFinishedAt)));
      row.append(el('td', date(entry.expiresAt)));
      const cell = el('td');
      cell.append(link('View entry', entryHref(entry.id)));
      row.append(cell);
      body.append(row);
    });
    show('board-entries', body.children.length > 0);
    show('board-empty', body.children.length === 0);
  }

  // ---- /board/entry/?id= ----
  function fact(list, term, value) {
    if (!value) return;
    list.append(el('dt', term), el('dd', value));
  }

  function groupRows(table, groups, key) {
    const body = table.querySelector('tbody');
    body.replaceChildren();
    (Array.isArray(groups) ? groups : []).forEach((group) => {
      const row = document.createElement('tr');
      row.append(el('td', `${str(group.shortId)} ${str(group.title)}`.trim()));
      countCells(row, group[key]);
      body.append(row);
    });
  }

  function testList(entry) {
    const container = $('board-tests');
    container.replaceChildren();
    const tests = Array.isArray(entry.tests) ? entry.tests : [];
    (Array.isArray(entry.groups) ? entry.groups : []).forEach((group) => {
      const mine = tests.filter((test) => test.groupShortId === group.shortId);
      if (!mine.length) return;
      const details = document.createElement('details');
      const counts = mine.reduce((all, test) => ({ ...all, [test.outcome]: (all[test.outcome] || 0) + 1 }), {});
      details.append(el('summary', `${str(group.shortId)} ${str(group.title)} (${mine.length} tests: ${countsText(counts)})`));
      const table = el('table', null, 'board-table');
      const head = document.createElement('tr');
      ['Test', 'Outcome', ''].forEach((heading) => head.append(el('th', heading)));
      table.append(document.createElement('thead'));
      table.tHead.append(head);
      const body = document.createElement('tbody');
      mine.forEach((test) => {
        const row = document.createElement('tr');
        row.append(el('td', `${str(test.shortId)} ${str(test.title)}`.trim()));
        row.append(el('td', OUTCOME_LABELS[test.outcome] || ''));
        row.append(el('td', test.optional === true ? 'Optional' : ''));
        body.append(row);
      });
      table.append(body);
      details.append(table);
      container.append(details);
    });
  }

  async function entryPage() {
    const id = str(query.get('id'));
    if (!ENTRY_ID.test(id)) return fail('This entry reference is not valid.');
    const { ok, status, data } = await getJson('/board/api/entries/' + encodeURIComponent(id));
    if (!ok || !data) return fail(status === 404 ? 'There is no entry with this reference.' : 'This entry could not be loaded. Please try again later.');
    if (data.status === 'withdrawn') {
      $('board-title').textContent = 'Withdrawn entry';
      document.title = 'Results board: withdrawn entry';
      const on = date(data.statusChangedAt);
      return fail(`This entry was withdrawn by its publisher${on ? ` on ${on}` : ''}.`);
    }

    const publisher = data.publisher || {};
    const product = [str(publisher.product), str(publisher.productVersion)].filter(Boolean).join(' ');
    $('board-title').textContent = `${str(publisher.organisation)}: ${product}`;
    document.title = `Results board: ${str(publisher.organisation)}`;
    if (SUITE_ID.test(str(data.suite?.id))) {
      const crumb = $('board-crumb-suite');
      crumb.textContent = `${str(data.ig?.shortName)} ${str(data.ig?.version)}`;
      crumb.href = '/board/suite/?id=' + encodeURIComponent(data.suite.id);
    }
    const states = {
      superseded: `Superseded on ${date(data.statusChangedAt)} by a newer entry from this publisher for the same suite.`,
      expired: `Expired on ${date(data.expiresAt)}. Kept for the record; not on the board.`
    };
    if (states[data.state]) {
      $('board-state').textContent = states[data.state];
      show('board-state');
    }
    $('board-tested').textContent = `${str(data.tested)}.`;

    const facts = $('board-facts');
    fact(facts, 'Organisation', str(publisher.organisation));
    fact(facts, 'Product', product);
    fact(facts, 'Publisher identity', IDENTITY_LABELS[publisher.verificationLevel] || 'Self-declared');
    if (publisher.synthetic === true) fact(facts, 'Data', 'Synthetic demo entry, not a real system');
    fact(facts, 'Test suite', `${str(data.suite?.title)} (${str(data.suite?.id)})`);
    fact(facts, 'Implementation guide', `${str(data.ig?.package)} ${str(data.ig?.version)}`);
    fact(facts, 'Test kit', `${str(data.kit?.name)} ${str(data.kit?.version)}`);
    fact(facts, 'Inferno', str(data.infernoCoreVersion));
    fact(facts, 'Validator', str(data.validator) || 'Not recorded');
    fact(facts, 'Terminology server', str(data.terminologyServer) || 'Not recorded');
    (Array.isArray(data.suiteOptions) ? data.suiteOptions : []).forEach((option) =>
      fact(facts, 'Suite option', `${str(option.id)}: ${str(option.value)}`));
    fact(facts, 'Run finished', date(data.runFinishedAt));
    fact(facts, 'Published', date(data.publishedAt));
    fact(facts, 'Expires', date(data.expiresAt));

    const notRun = (Array.isArray(data.notRunGroups) ? data.notRunGroups : [])
      .map((group) => `${str(group.shortId)} ${str(group.title)}`.trim());
    $('board-scope').textContent = data.scope === 'full_suite'
      ? 'Full suite: every required test has a result.'
      : `Partial run: some required tests were not run.${notRun.length ? ` Groups not run: ${notRun.join('; ')}.` : ''}`;
    const totals = $('board-totals').querySelector('tbody');
    totals.replaceChildren();
    [['Required', 'required'], ['Optional', 'optional']].forEach(([label, key]) => {
      const row = document.createElement('tr');
      row.append(el('th', label));
      countCells(row, data.totals?.[key]);
      totals.append(row);
    });
    groupRows($('board-groups'), data.groups, 'required');
    testList(data);

    $('board-digest').textContent = str(data.evidenceDigest);
    $('board-json').href = '/board/api/entries/' + encodeURIComponent(id);
    $('board-summary').href = '/board/api/entries/' + encodeURIComponent(id) + '/summary';
    $('board-testreport').href = '/board/fhir/TestReport/' + encodeURIComponent(id);
    show('board-withdraw', true);
    show('board-entry');

    $('board-withdraw-form').addEventListener('submit', async (event) => {
      event.preventDefault();
      const token = $('board-withdraw-token').value.trim();
      const status = $('board-withdraw-status');
      if (!/^[A-Za-z0-9_-]{43}$/.test(token)) {
        status.textContent = 'Enter the 43-character management token you saved when you first published.';
        return;
      }
      status.textContent = 'Withdrawing…';
      try {
        const result = await getJson('/board/api/entries/' + encodeURIComponent(id), {
          method: 'DELETE', headers: { Authorization: 'Bearer ' + token }
        });
        if (!result.ok) throw new Error(result.data?.error || 'The entry could not be withdrawn.');
        location.reload();
      } catch (error) {
        status.textContent = error.message || 'The entry could not be withdrawn. Please try again.';
      }
    });
  }

  // ---- /board/publish/#session= ----
  function publishPage(config) {
    const session = $('board-session');
    let previewed = '';
    show('board-paused', config.paused === true);

    function mode() {
      return document.querySelector('input[name="board-publisher-mode"]:checked')?.value || 'new';
    }

    function setMode() {
      show('board-new-publisher', mode() === 'new');
      show('board-existing-publisher', mode() === 'existing');
    }

    async function preview() {
      const id = session.value.trim();
      const status = $('board-load-status');
      previewed = '';
      show('board-preview', false);
      show('board-publish', false);
      if (!SESSION_ID.test(id)) {
        status.textContent = 'A session ID contains only letters, numbers, hyphens and underscores.';
        return;
      }
      status.textContent = 'Reading the session’s current results…';
      try {
        const { ok, data } = await getJson('/board/api/preview', {
          method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ sessionId: id })
        });
        if (!ok || !data?.summary) throw new Error(data?.error || 'The preview could not be made.');
        const summary = data.summary;
        $('board-preview-tested').textContent = `${str(data.tested)}, run finished ${date(summary.runFinishedAt)}.`;
        const notRun = (Array.isArray(summary.notRunGroups) ? summary.notRunGroups : [])
          .map((group) => `${str(group.shortId)} ${str(group.title)}`.trim());
        $('board-preview-scope').textContent = summary.scope === 'full_suite'
          ? `Full suite. Required tests: ${countsText(summary.totals?.required)}.`
          : `Partial run. Required tests: ${countsText(summary.totals?.required)}.${notRun.length ? ` Groups not run: ${notRun.join('; ')}.` : ''}`;
        groupRows($('board-preview-groups'), summary.groups, 'required');
        const tests = Array.isArray(summary.tests) ? summary.tests.length : 0;
        $('board-preview-detail').textContent = `The entry also lists each of the ${tests} tests with its number, title and ` +
          `outcome. Evidence digest: ${str(data.evidenceDigest)}.`;
        previewed = id;
        status.textContent = '';
        show('board-preview');
        show('board-publish');
      } catch (error) {
        status.textContent = error.message || 'The preview service is unavailable. Please try again later.';
      }
    }

    async function publish(event) {
      event.preventDefault();
      const status = $('board-publish-status');
      if (!previewed) return;
      const consent = {
        publicDisplay: $('board-consent-public').checked,
        notCertification: $('board-consent-certification').checked,
        testDataOnly: $('board-consent-data').checked
      };
      if (!Object.values(consent).every(Boolean)) {
        status.textContent = 'Confirm all three statements to publish.';
        return;
      }
      const version = $('board-product-version').value.trim();
      const payload = { sessionId: previewed, consent };
      if (mode() === 'existing') {
        payload.publisherSlug = $('board-slug').value.trim();
        payload.managementToken = $('board-token').value.trim();
        if (version) payload.publisher = { productVersion: version };
      } else {
        payload.publisher = {
          organisation: $('board-organisation').value.trim(),
          product: $('board-product').value.trim(),
          productVersion: version
        };
      }
      const button = event.submitter || $('board-publish').querySelector('button[type=submit]');
      button.disabled = true;
      status.textContent = 'Publishing…';
      try {
        const { ok, data } = await getJson('/board/api/entries', {
          method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(payload)
        });
        if (!ok || !ENTRY_ID.test(str(data?.id))) throw new Error(data?.error || 'The result could not be published.');
        // The session ID has done its job; drop it from the page.
        session.value = '';
        previewed = '';
        $('board-done-link').href = entryHref(data.id);
        $('board-done-badge').src = '/board/badges/' + encodeURIComponent(data.id) + '.svg';
        $('board-done-badge').alt = str(data.entry?.tested);
        $('board-snippet-html').value = str(data.snippets?.html);
        $('board-snippet-markdown').value = str(data.snippets?.markdown);
        if (typeof data.managementToken === 'string') {
          $('board-done-slug').textContent = str(data.publisherSlug);
          $('board-done-token').textContent = data.managementToken;
          show('board-token-panel');
        }
        ['board-load', 'board-preview', 'board-publish'].forEach((id) => show(id, false));
        show('board-done');
        $('board-done').scrollIntoView({ block: 'start' });
      } catch (error) {
        status.textContent = error.message || 'The result could not be published. Please try again.';
      } finally {
        button.disabled = false;
      }
    }

    document.querySelectorAll('input[name="board-publisher-mode"]').forEach((radio) =>
      radio.addEventListener('change', setMode));
    session.addEventListener('input', () => {
      previewed = '';
      show('board-preview', false);
      show('board-publish', false);
    });
    $('board-load').addEventListener('submit', (event) => {
      event.preventDefault();
      preview();
    });
    $('board-publish').addEventListener('submit', publish);
    document.querySelectorAll('[data-copy]').forEach((button) => button.addEventListener('click', async () => {
      const source = $(button.dataset.copy);
      try {
        await navigator.clipboard.writeText(source.value ?? source.textContent);
        $('board-copy-status').textContent = 'Copied.';
      } catch (_error) {
        $('board-copy-status').textContent = 'Copy failed. Select the text and copy it.';
      }
    }));
    setMode();

    if (linkedSession) {
      session.value = linkedSession;
      preview();
    }
  }

  async function start() {
    const config = await boardConfig();
    if (!config) return;
    show('board-content');
    try {
      if (page === 'home') await home(config);
      else if (page === 'suite') await suite(config);
      else if (page === 'entry') await entryPage(config);
      else if (page === 'publish') publishPage(config);
    } catch (_error) {
      fail('The results board is unavailable just now. Please try again later.');
    }
  }

  start();
})();
