import { createHash } from 'node:crypto';

export class CatalogError extends Error {
  constructor(status, code, retryAfter = 60) { super(code); Object.assign(this, {status, code, retryAfter}); }
}
const normalize = value => String(value ?? '').normalize('NFD').replace(/\p{Diacritic}/gu, '')
  .toLowerCase().replace(/[^\p{L}\p{N}]+/gu, ' ').trim();
export function isbn(value) {
  const s = String(value ?? '').toUpperCase().replace(/^URN:ISBN:|^ISBN[: ]*/, '').replace(/[-\s]/g, '');
  if (/^\d{13}$/.test(s) && [...s].reduce((n,c,i) => n + Number(c)*(i%2 ? 3 : 1),0)%10 === 0) return s;
  if (/^\d{9}[\dX]$/.test(s) && [...s].reduce((n,c,i) => n + (c === 'X' ? 10 : Number(c))*(10-i),0)%11 === 0) return s;
  return null;
}
export function validateInput(input) {
  if (!input || typeof input !== 'object' || Array.isArray(input) ||
      Object.keys(input).some(k => !['isbn','title','author'].includes(k))) throw new CatalogError(400,'invalid_lookup');
  const values = {};
  for (const [key, max] of [['isbn',40],['title',500],['author',300]]) {
    if (input[key] != null && (typeof input[key] !== 'string' || input[key].length > max)) throw new CatalogError(400,'invalid_lookup');
    values[key] = (input[key] ?? '').trim();
  }
  const identifier = isbn(values.isbn);
  if (values.isbn && !identifier) throw new CatalogError(400,'invalid_isbn');
  if (!identifier && (!normalize(values.title) || !normalize(values.author) || values.author === 'Unknown author'))
    throw new CatalogError(400,'insufficient_identifiers');
  return {isbn: identifier, title: values.title, author: values.author};
}
const fields = `id title description release_year rating ratings_count users_count cached_tags contributions { author { name } } book_series { position series { name } }`;
function publicationYear(value) {
  return Number.isInteger(value) && value >= 1 && value <= 9999 ? value : null;
}
function tagNames(tags) {
  return Array.isArray(tags) ? [...new Set(tags.map(t => typeof t === 'string' ? t : t?.tag ?? t?.name)
    .filter(t => typeof t === 'string' && t.trim()).map(t => t.trim().slice(0,100)))].slice(0,30) : [];
}
function moodNames(tags) {
  if (!Array.isArray(tags)) return [];
  return tagNames(tags.map(item => {
    const mood = typeof item === 'string' ? item : item?.tag ?? item?.name;
    return typeof mood === 'string'
      ? mood.trim().replace(/^(?=\[|.*\]$)\[?"([^"]+)"\]?$/, '$1')
      : mood;
  }));
}
function warningTags(categories) {
  return Object.entries(categories ?? {}).flatMap(([category, tags]) => {
    const name = normalize(category).replaceAll(' ', '');
    return (name === 'contentwarning' || name === 'contentwarnings') && Array.isArray(tags) ? tags : [];
  });
}
function metadata(record, edition = null, matchedISBN = null) {
  if (!Number.isInteger(record?.id) || record.id <= 0) throw new CatalogError(502,'invalid_catalog_response');
  const ratingsCount = Number.isSafeInteger(record.ratings_count) && record.ratings_count >= 0
    ? record.ratings_count : null;
  const rating = typeof record.rating === 'string' && record.rating.trim() ? Number(record.rating) : record.rating;
  const editionID = Number.isInteger(edition?.id) && edition.id > 0 ? edition.id : null;
  const editionYear = publicationYear(edition?.release_year);
  return {
    bookID: record.id,
    description: typeof record.description === 'string' ? record.description : null,
    series: (record.book_series ?? []).slice(0,20).filter(s => typeof s.series?.name === 'string')
      .map(s => ({name: s.series.name.slice(0,300), position: Number.isFinite(s.position) ? s.position : null})),
    genres: tagNames(record.cached_tags?.Genre),
    moods: moodNames(record.cached_tags?.Mood).filter(m => bookMoods.has(m.toLowerCase())),
    contentWarnings: tagNames(warningTags(record.cached_tags)),
    rating: ratingsCount > 0 && Number.isFinite(rating) && rating >= 0 && rating <= 5 ? rating : null,
    ratingsCount,
    exactEdition: editionID && Number.isInteger(edition.pages) && edition.pages > 0
      ? {id: editionID, isbn: matchedISBN, pages: edition.pages} : null,
    publisher: editionID && typeof edition.publisher?.name === 'string' && edition.publisher.name.trim()
      ? edition.publisher.name.trim().slice(0,300) : null,
    publicationYears: {
      releaseYear: publicationYear(record.release_year),
      exactEdition: editionID && editionYear ? {id: editionID, isbn: matchedISBN, year: editionYear} : null
    }
  };
}

const previewCount = 6;
const similarBooksLimit = 10;
const similarBooksCandidateLimit = 30;
const tastePoolLimit = 200;
const tasteSeedLimit = 10;
const moodPageSize = 48;
const discoverPageSize = 36;
const bookMoods = new Set([
  'adventurous', 'challenging', 'dark', 'emotional', 'funny', 'hopeful', 'informative',
  'inspiring', 'lighthearted', 'mysterious', 'reflective', 'relaxing', 'sad', 'tense'
]);
const seriesPageSize = 24;
const seriesBatchSize = 100;
const authorRole = '_or:[{contribution:{_is_null:true}},{contribution:{_eq:"Author"}},{contribution:{_eq:"author"}}]';
const cardIdentityFields = 'id title subtitle cached_image release_year rating ratings_count ' +
  'default_cover_edition { isbn_13 isbn_10 pages publisher { name } } ' +
  'contributions(where:{' + authorRole + '},limit:4) { author { name } }';
const cardFields = cardIdentityFields + ' description';
const seriesOrder = 'order_by:[{position:asc_nulls_last},{book_id:asc},{id:asc}]';
const editionLanguage = 'language { code2 code3 }';
const authorEditionFields = `title isbn_13 isbn_10 pages publisher { name } cached_image image { url } ${editionLanguage}`;
const editionOrder = 'order_by:[{users_count:desc_nulls_last},{id:asc}]';
const seriesFields = `position book {
  ${cardFields} canonical_id users_count
  default_cover_edition { ${editionLanguage} }
  preferred: editions(where:{language:{_or:[{code2:{_eq:$language}},{code3:{_eq:$language}}]},
    canonical_id:{_is_null:true}},order_by:[{users_count:desc_nulls_last},{id:asc}],limit:1) {
    title isbn_13 isbn_10 cached_image
  }
}`;

function coverURL(value) {
  try {
    const url = new URL(value);
    return url.protocol === 'https:' && url.hostname.endsWith('.hardcover.app') &&
      !url.username && !url.password && !url.port ? url.href : null;
  } catch { return null; }
}

function discoveryCard(book, preferred) {
  if (!Number.isInteger(book?.id) || book.id <= 0 || typeof book.title !== 'string' || !book.title.trim()) return null;
  const edition = preferred ?? book.default_cover_edition;
  const title = preferred?.title?.trim() || book.title;
  return {
    id: book.id,
    title: title.slice(0,500),
    subtitle: typeof book.subtitle === 'string' && book.subtitle.trim() ? book.subtitle.slice(0,500) : null,
    author: [...new Set((book.contributions ?? []).map(item => item.author?.name).filter(Boolean))]
      .join(', ').slice(0,300),
    description: typeof book.description === 'string' ? book.description : null,
    coverURL: coverURL(preferred ? preferred.cached_image?.url : book.cached_image?.url),
    isbns: [...new Set([isbn(edition?.isbn_13), isbn(edition?.isbn_10)].filter(Boolean))],
    rating: Number.isFinite(Number(book.rating)) && Number(book.ratings_count) > 0
      ? Number(book.rating) : null,
    ratingsCount: Number.isSafeInteger(book.ratings_count) && book.ratings_count > 0
      ? book.ratings_count : null,
    pageCount: [edition?.pages, book.default_cover_edition?.pages]
      .find(pages => Number.isInteger(pages) && pages > 0) ?? null,
    publisher: [edition?.publisher?.name, book.default_cover_edition?.publisher?.name]
      .find(name => typeof name === 'string' && name.trim())?.trim().slice(0,300) ?? null,
    releaseYear: publicationYear(book.release_year)
  };
}

/// Maps one Typesense search document to the same card shape as discovery.
function searchCard(doc) {
  const id = Number(doc?.id);
  if (!Number.isInteger(id) || id <= 0 || typeof doc?.title !== 'string' || !doc.title.trim()) return null;
  const authors = Array.isArray(doc.author_names) ? doc.author_names.filter(name => typeof name === 'string') : [];
  return {
    id,
    title: doc.title.slice(0,500),
    subtitle: typeof doc.subtitle === 'string' && doc.subtitle.trim() ? doc.subtitle.slice(0,500) : null,
    author: [...new Set(authors)].join(', ').slice(0,300),
    description: typeof doc.description === 'string' ? doc.description : null,
    coverURL: coverURL(doc.image?.url),
    isbns: [...new Set((Array.isArray(doc.isbns) ? doc.isbns : []).map(isbn).filter(Boolean))].slice(0,4),
    rating: Number.isFinite(Number(doc.rating)) && Number(doc.ratings_count) > 0 ? Number(doc.rating) : null,
    ratingsCount: Number.isSafeInteger(doc.ratings_count) && doc.ratings_count > 0 ? doc.ratings_count : null,
    pageCount: Number.isInteger(doc.pages) && doc.pages > 0 ? doc.pages : null,
    publisher: null,
    releaseYear: publicationYear(doc.release_year)
  };
}

function seriesLanguage(value) {
  return typeof value === 'string' && /^[a-z]{2,3}$/.test(value) && !['und','mul','zxx'].includes(value)
    ? value : '';
}

function editionMatchesLanguage(edition, language) {
  return Boolean(language && [edition?.language?.code2, edition?.language?.code3].includes(language));
}

function authorDiscoveryCard(book, language) {
  const defaultEdition = book.default_cover_edition;
  const useDefault = !language || editionMatchesLanguage(defaultEdition, language);
  const editions = book.matching_editions ?? [];
  const preferred = useDefault ? null : editions.find(edition => edition.title?.trim());
  if (!useDefault && !preferred) return null;

  const card = discoveryCard(book, preferred);
  if (!card) return null;

  const sources = [preferred, useDefault ? defaultEdition : null, ...(book.cover_editions ?? []), ...editions];
  const urls = [...new Set([
    useDefault ? book.cached_image?.url : null,
    ...sources.flatMap(edition => [edition?.cached_image?.url, edition?.image?.url])
  ].map(coverURL).filter(Boolean))];
  const isbns = [...new Set(sources.flatMap(edition => [isbn(edition?.isbn_13), isbn(edition?.isbn_10)]).filter(Boolean))];
  return {...card, coverURL:urls[0] ?? null, alternateCoverURLs:urls.slice(1,4), isbns:isbns.slice(0,4), language:language || null};
}

function recommendationCard(record, affinity = null) {
  const book = authorDiscoveryCard(record, '');
  if (!book) return null;
  const language = record.default_cover_edition?.language;
  return {book:{...book,description:null,language:seriesLanguage(language?.code2) || seriesLanguage(language?.code3) || null},
    genres:tagNames(record.cached_tags?.Genre),moods:moodNames(record.cached_tags?.Mood).filter(m => bookMoods.has(m.toLowerCase())),
    ...(Number.isFinite(affinity) ? {affinity} : {})};
}

function seriesEntries(members, currentID, language) {
  const works = new Map();
  const positions = new Map();
  const rank = entry => [entry.book.id === currentID, entry.languageRank,
    entry.canonicalID === entry.book.id, entry.usersCount];
  function keepPreferred(groups, key, entry) {
    const previous = groups.get(key);
    if (!previous) {
      groups.set(key, entry);
      return;
    }
    const previousRank = rank(previous);
    const nextRank = rank(entry);
    const difference = nextRank.findIndex((value, index) => value !== previousRank[index]);
    if (difference !== -1 && nextRank[difference] > previousRank[difference]) {
      groups.set(key, {...entry, position: previous.position});
    }
  }

  for (const {book, position} of members) {
    const defaultLanguage = book?.default_cover_edition?.language;
    const defaultMatches = editionMatchesLanguage(book?.default_cover_edition, language);
    const preferred = language && !defaultMatches ? book?.preferred?.[0] : null;
    const card = discoveryCard(book, preferred);
    if (!card) continue;
    card.language = (preferred ? language : seriesLanguage(defaultLanguage?.code2) || seriesLanguage(defaultLanguage?.code3)) || null;
    const canonicalID = validCatalogID(book.canonical_id) ? book.canonical_id : book.id;
    keepPreferred(works, canonicalID, {book:card, canonicalID, position:Number.isFinite(position) ? position : null,
      languageRank:defaultMatches ? 2 : preferred ? 1 : 0, usersCount:book.users_count ?? 0});
  }

  // Hardcover also lists unlinked translations at the same numbered position.
  // Unnumbered entries have no such slot and stay separate by work ID.
  for (const entry of works.values()) {
    const key = entry.position ?? `work:${entry.canonicalID}`;
    keepPreferred(positions, key, entry);
  }
  return [...positions.values()].map(({book, position}) => ({book, position}));
}

function validCatalogID(id) {
  return Number.isInteger(id) && id > 0 && id <= 2147483647;
}

function tasteSeeds(value) {
  if (value == null) return [];
  if (!Array.isArray(value) || value.length > tasteSeedLimit) throw new CatalogError(400,'invalid_taste_seeds');
  const byID = new Map();
  for (const seed of value) {
    if (!seed || typeof seed !== 'object' || Array.isArray(seed) ||
        Object.keys(seed).some(key => !['bookID','strength'].includes(key)) ||
        !validCatalogID(seed.bookID) || !Number.isInteger(seed.strength) || seed.strength < 1 || seed.strength > 5)
      throw new CatalogError(400,'invalid_taste_seeds');
    byID.set(seed.bookID, Math.max(seed.strength, byID.get(seed.bookID) ?? 0));
  }
  return [...byID].map(([bookID,strength]) => ({bookID,strength}))
    .sort((a,b) => b.strength-a.strength || a.bookID-b.bookID).slice(0,tasteSeedLimit);
}

/// One Render process, with bounded memory and no persisted user/library data.
export class Catalog {
  constructor({token, googleBooksKey, isbnLabKey, fetcher = fetch, now = Date.now, dailyLimit = 4500, minuteLimit = 50, interval = 1100,
    userToken = false} = {}) {
    Object.assign(this, {token, googleBooksKey, isbnLabKey, fetcher, now, dailyLimit, minuteLimit, interval, userToken});
    this.cache = new Map(); this.inflight = new Map(); this.clients = new Map(); this.proxyCache = new Map(); this.proxyInflight = new Map();
    this.day = ''; this.used = 0; this.minute = []; this.next = 0; this.blockedUntil = 0;
  }
  /// A per-request Catalog for a connected user's own Hardcover token.
  /// Fresh cache/inflight/budget/block state: nothing fetched with a user
  /// token is stored in or served from the shared cache, and that token's
  /// quota, rate limit, or failure never touches the shared catalog. The
  /// token lives only in this throwaway instance for one HTTP request.
  forUserToken(token) {
    return new Catalog({token, googleBooksKey:this.googleBooksKey, isbnLabKey:this.isbnLabKey,
      fetcher:this.fetcher, now:this.now, interval:0, userToken:true});
  }
  limitClient(address) {
    const time = this.now();
    // Never retain raw client IPs, and bound this map even under many distinct callers.
    const key = createHash('sha256').update(address ?? 'unknown').digest('hex');
    let client = this.clients.get(key);
    if (!client || client.until <= time) client = {used: 0, until: time + 60000};
    if (client.used >= 30) throw new CatalogError(429,'client_rate_limit',Math.ceil((client.until-time)/1000));
    client.used += 1;
    if (this.clients.size >= 2000) {
      for (const [k,v] of this.clients) if (v.until <= time) this.clients.delete(k);
      if (this.clients.size >= 2000) this.clients.delete(this.clients.keys().next().value);
    }
    this.clients.set(key,client);
  }
  /// Google Books / ISBNLab proxies. Their API keys live only in this
  /// process's environment — never in the app binary, never logged, never
  /// in a response. Fail closed with a clear code when a key is unset so
  /// the app degrades to its existing fallbacks. Results are cached
  /// (bounded, hashed keys) so testers share quota instead of burning it.
  async proxyCached(key, load) {
    const cached = this.proxyCache.get(key);
    if (cached && cached.until > this.now()) return cached.value;
    if (this.proxyInflight.has(key)) return this.proxyInflight.get(key);
    if (this.proxyInflight.size >= 12) throw new CatalogError(503,'catalog_busy',15);
    const job = load().then(result => {
      if (this.proxyCache.size >= 1000) this.proxyCache.delete(this.proxyCache.keys().next().value);
      const empty = !result || (Array.isArray(result.items) && !result.items.length) ||
        (Array.isArray(result.subjects) && Array.isArray(result.genres) &&
         !result.subjects.length && !result.genres.length);
      this.proxyCache.set(key,{value: result, until: this.now() + (empty ? 3600000 : 86400000)});
      return result;
    }).finally(() => this.proxyInflight.delete(key));
    this.proxyInflight.set(key,job);
    return job;
  }
  async proxyJSON(url, init, prefix) {
    let response;
    try { response = await this.fetcher(url, {...init, signal:AbortSignal.timeout(20000)}); }
    catch { throw new CatalogError(503,`${prefix}_unavailable`); }
    if (response.status === 429) {
      const delay = Math.min(86400,Math.max(60,Number(response.headers.get('retry-after')) || 60));
      throw new CatalogError(429,`${prefix}_rate_limit`,delay);
    }
    if (response.status === 401 || response.status === 403)
      throw new CatalogError(503,`${prefix}_authentication`);
    if (response.status === 404) return null;
    if (!response.ok) throw new CatalogError(503,`${prefix}_unavailable`);
    let text;
    try { text = await response.text(); } catch { throw new CatalogError(502,`invalid_${prefix}_response`); }
    if (text.length > 2000000) throw new CatalogError(502,`invalid_${prefix}_response`);
    try { return JSON.parse(text); } catch { throw new CatalogError(502,`invalid_${prefix}_response`); }
  }
  async googleBooks(input) {
    if (!this.googleBooksKey) throw new CatalogError(503,'google_books_not_configured');
    if (!input || typeof input !== 'object' || Array.isArray(input) ||
        Object.keys(input).some(k => !['q','maxResults','fields'].includes(k)))
      throw new CatalogError(400,'invalid_google_books_query');
    const q = typeof input.q === 'string' ? input.q.trim() : '';
    const maxResults = input.maxResults ?? 5;
    const fields = input.fields ?? null;
    if (!q || q.length > 600 || !Number.isInteger(maxResults) || maxResults < 1 || maxResults > 40 ||
        (fields !== null && (typeof fields !== 'string' || fields.length > 200 ||
          !/^[A-Za-z0-9(),/ ]+$/.test(fields))))
      throw new CatalogError(400,'invalid_google_books_query');
    const key = createHash('sha256').update(JSON.stringify(['google-books',q,maxResults,fields])).digest('hex');
    return this.proxyCached(key, async () => {
      const url = new URL('https://www.googleapis.com/books/v1/volumes');
      url.searchParams.set('q',q);
      url.searchParams.set('maxResults',String(maxResults));
      if (fields) url.searchParams.set('fields',fields);
      url.searchParams.set('key',this.googleBooksKey);
      const result = await this.proxyJSON(url, {
        headers:{'User-Agent':'ReadingTrackerMetadata/1.0 (github.com/ninanguyen26/reading_tracker_native)'}
      }, 'google_books');
      if (!result || typeof result !== 'object' || Array.isArray(result))
        throw new CatalogError(502,'invalid_google_books_response');
      return result;
    });
  }
  async isbnLab(input) {
    if (!this.isbnLabKey) throw new CatalogError(503,'isbnlab_not_configured');
    if (!input || typeof input !== 'object' || Array.isArray(input) ||
        Object.keys(input).some(k => k !== 'isbn'))
      throw new CatalogError(400,'invalid_isbnlab_query');
    const identifier = isbn(input.isbn);
    if (!identifier) throw new CatalogError(400,'invalid_isbn');
    const key = createHash('sha256').update(JSON.stringify(['isbnlab',identifier])).digest('hex');
    return this.proxyCached(key, async () => {
      const result = await this.proxyJSON(`https://www.isbnlab.com/api/book/isbn/${identifier}`, {
        headers:{'Authorization':`Bearer ${this.isbnLabKey}`,'Accept':'application/ld+json',
          'User-Agent':'ReadingTrackerMetadata/1.0 (github.com/ninanguyen26/reading_tracker_native)'}
      }, 'isbnlab');
      // No record: an empty shape the app already parses as no metadata.
      if (result === null) return {subjects:[],genres:[]};
      if (typeof result !== 'object' || Array.isArray(result))
        throw new CatalogError(502,'invalid_isbnlab_response');
      return result;
    });
  }
  async lookup(input) {
    const value = validateInput(input);
    // Include fallback identifiers: the same missing ISBN can accompany different title/author pairs.
    const key = createHash('sha256').update(JSON.stringify(value)).digest('hex');
    return this.cached(key, () => this.match(value));
  }
  async cached(key, load) {
    const cached = this.cache.get(key);
    if (cached && cached.until > this.now()) return cached.value;
    if (this.inflight.has(key)) return this.inflight.get(key);
    if (!this.token) throw new CatalogError(503,'catalog_not_configured');
    if (this.inflight.size >= 12) throw new CatalogError(503,'catalog_busy',15);
    const job = load().then(result => {
      if (this.cache.size >= 1000) this.cache.delete(this.cache.keys().next().value);
      this.cache.set(key,{value: result, until: this.now() + (result ? 86400000 : 3600000)});
      return result;
    }).finally(() => this.inflight.delete(key));
    this.inflight.set(key,job);
    return job;
  }
  async discovery(input) {
    if (!input || typeof input !== 'object' || Array.isArray(input)) throw new CatalogError(400,'invalid_discovery');
    const {language: requestedLanguage, ...lookup} = input;
    const language = seriesLanguage(requestedLanguage);
    if (requestedLanguage != null && !language) throw new CatalogError(400,'invalid_discovery');
    let bookID;
    if (Object.hasOwn(lookup, 'bookID')) {
      if (Object.keys(lookup).length !== 1 || !validCatalogID(lookup.bookID)) throw new CatalogError(400,'invalid_discovery');
      bookID = lookup.bookID;
    } else {
      bookID = (await this.lookup(lookup))?.bookID;
    }
    return bookID ? this.cached(`discovery:${bookID}:${language}`, () => this.relatedBooks(bookID, language)) : null;
  }
  async recommendationPool(seeds) {
    if (!seeds.length) return {candidates:[],moods:[],genres:[]};
    const key = `taste-pool:${JSON.stringify(seeds)}`;
    try {
      return await this.cached(key, async () => {
        const seedIDs = seeds.map(seed => seed.bookID);
        const source = await this.query(`query TasteSeeds($ids:[Int!]!) {
          books(where:{id:{_in:$ids}},limit:${tasteSeedLimit}) { id cached_similar_book_ids }
        }`, {ids:seedIDs}, {allowForbidden:true});
        if (!Array.isArray(source.books)) throw new CatalogError(502,'invalid_catalog_response');
        const strengths = new Map(seeds.map(seed => [seed.bookID,seed.strength]));
        const scores = new Map();
        for (const record of source.books) {
          const strength = strengths.get(record.id);
          if (!strength || !Array.isArray(record.cached_similar_book_ids)) continue;
          const seen = new Set();
          record.cached_similar_book_ids.filter(validCatalogID).forEach((id,index) => {
            if (seedIDs.includes(id) || !seen.add(id)) return;
            scores.set(id,(scores.get(id) ?? 0) + strength / Math.sqrt(index + 1));
          });
        }
        const rankedIDs = [...scores].sort((a,b) => b[1]-a[1] || a[0]-b[0])
          .slice(0,tastePoolLimit).map(([id]) => id);
        if (!rankedIDs.length) return {candidates:[],moods:[],genres:[]};
        const details = await this.query(`query TastePool($ids:[Int!]!) {
          books(where:{id:{_in:$ids}},limit:${tastePoolLimit}) {
            ${cardIdentityFields}
            cached_tags
            default_cover_edition { ${authorEditionFields} }
          }
        }`, {ids:rankedIDs}, {allowForbidden:true});
        if (!Array.isArray(details.books)) throw new CatalogError(502,'invalid_catalog_response');
        const byID = new Map(details.books.map(record => [record.id,record]));
        const candidates = rankedIDs.map(id => {
          const record = byID.get(id);
          return record ? recommendationCard(record,scores.get(id)) : null;
        }).filter(Boolean);
        const moodScores = new Map();
        const genreScores = new Map();
        for (const candidate of candidates) {
          const score = candidate.affinity ?? 0;
          for (const mood of new Set(candidate.moods.map(value => value.toLowerCase()))) {
            if (bookMoods.has(mood)) moodScores.set(mood,(moodScores.get(mood) ?? 0)+score);
          }
          for (const genre of new Set(candidate.genres)) {
            if (/^[a-zA-Z ]{2,32}$/.test(genre)) genreScores.set(genre,(genreScores.get(genre) ?? 0)+score);
          }
        }
        const ordered = scores => [...scores].sort((a,b) => b[1]-a[1] || a[0].localeCompare(b[0])).map(([name]) => name);
        return {candidates,moods:ordered(moodScores),genres:ordered(genreScores)};
      });
    } catch (error) {
      if (error.code === 'catalog_query_forbidden' || error.code === 'catalog_query_failed')
        return {candidates:[],moods:[],genres:[]};
      throw error;
    }
  }
  async tasteProfile(input) {
    if (!input || typeof input !== 'object' || Array.isArray(input) ||
        Object.keys(input).some(key => key !== 'seeds')) throw new CatalogError(400,'invalid_taste_profile');
    const pool = await this.recommendationPool(tasteSeeds(input.seeds));
    return {moods:pool.moods,genres:pool.genres,hasSimilarBooks:pool.candidates.length > 0};
  }
  async moodBooks(input) {
    if (!input || typeof input !== 'object' || Array.isArray(input) ||
        Object.keys(input).some(key => !['mood','offset','seeds'].includes(key)) ||
        !bookMoods.has(input.mood)) throw new CatalogError(400,'invalid_mood_books');
    const {mood, offset = 0} = input;
    const seeds = tasteSeeds(input.seeds);
    if (!Number.isInteger(offset) || offset < 0 || offset > 5000 || (!seeds.length && offset % moodPageSize !== 0))
      throw new CatalogError(400,'invalid_mood_books');
    const pool = await this.recommendationPool(seeds);
    const similar = pool.candidates.filter(candidate => candidate.moods.some(tag => tag.toLowerCase() === mood));
    const direct = similar.slice(offset,offset+moodPageSize);
    if (direct.length === moodPageSize) return {candidates:direct,nextOffset:offset+moodPageSize};
    const broadOffset = Math.max(0,offset-similar.length);
    const broad = await this.cached(`mood-books:${mood}:${broadOffset}`, async () => {
      const query = `query MoodBooks($filter:books_bool_exp!, $offset:Int!) {
        books(where:$filter,order_by:[{users_count:desc_nulls_last},{id:asc}],offset:$offset,limit:${moodPageSize + 1}) {
          ${cardIdentityFields}
          cached_tags
          default_cover_edition { ${authorEditionFields} }
        }
      }`;
      const canonical_id = {_is_null:true};
      let result;
      try {
        const filter = {canonical_id,taggable_counts:{
          count:{_gt:0},tag:{tag:{_ilike:mood},tag_category:{category:{_ilike:'Mood'}}}
        }};
        result = await this.query(query, {filter, offset}, {allowForbidden:true});
      } catch (error) {
        if (error.code !== 'catalog_query_forbidden' && error.code !== 'catalog_query_failed') throw error;
        // Some tokens can read cached book tags but cannot filter through other catalog tables.
        const variants = [mood, mood[0].toUpperCase() + mood.slice(1)];
        const _or = variants.map(tag => ({cached_tags:{_contains:{Mood:[{tag}]}}}));
        result = await this.query(query, {filter:{canonical_id,_or}, offset}, {allowForbidden:true});
      }
      if (!Array.isArray(result.books)) throw new CatalogError(502,'invalid_catalog_response');
      const candidates = result.books.slice(0, moodPageSize).flatMap(record => {
        const card = recommendationCard(record);
        return card?.moods.some(tag => tag.toLowerCase() === mood) ? [card] : [];
      });
      return {candidates, nextOffset:result.books.length > moodPageSize && broadOffset < 4800 ? broadOffset + moodPageSize : null};
    });
    const poolIDs = new Set(pool.candidates.map(candidate => candidate.book.id));
    const candidates = [...direct,...broad.candidates.filter(candidate => !poolIDs.has(candidate.book.id))];
    return {candidates,nextOffset:broad.nextOffset == null ? null : similar.length+broad.nextOffset};
  }

  async discoverPicks(input) {
    if (!input || typeof input !== 'object' || Array.isArray(input) ||
        Object.keys(input).some(key => !['moods','genres','offset','seeds'].includes(key)))
      throw new CatalogError(400,'invalid_discover_picks');
    const {moods = [], genres = [], offset = 0} = input;
    const seeds = tasteSeeds(input.seeds);
    if (!Array.isArray(moods) || moods.length > 3 || !moods.every(mood => bookMoods.has(mood)) ||
        !Array.isArray(genres) || genres.length > 3 ||
        !genres.every(genre => typeof genre === 'string' && /^[a-zA-Z ]{2,32}$/.test(genre)) ||
        !Number.isInteger(offset) || offset < 0 || offset > 10000 || (!seeds.length && offset % discoverPageSize !== 0))
      throw new CatalogError(400,'invalid_discover_picks');
    const pool = await this.recommendationPool(seeds);
    const direct = pool.candidates.slice(offset,offset+discoverPageSize);
    if (direct.length === discoverPageSize) return {candidates:direct,nextOffset:offset+discoverPageSize};
    const broadOffset = Math.max(0,offset-pool.candidates.length);
    const profileMoods = [...new Set([...pool.moods.slice(0,2),...moods])].slice(0,3);
    const profileGenres = [...new Set([...pool.genres.slice(0,2),...genres])].slice(0,3);
    const canonical_id = {_is_null:true};
    const filters = [
      ...profileMoods.sort().flatMap(mood => [mood,mood[0].toUpperCase()+mood.slice(1)]
        .map(tag => ({cached_tags:{_contains:{Mood:[{tag}]}}}))),
      ...profileGenres.sort().map(tag => ({cached_tags:{_contains:{Genre:[{tag}]}}}))
    ];
    const fields = `${cardIdentityFields} cached_tags default_cover_edition { ${authorEditionFields} }`;
    const page = `order_by:[{users_count:desc_nulls_last},{id:asc}],offset:$offset,limit:${discoverPageSize + 1}`;
    const broad = await this.cached(`discover-picks:${JSON.stringify([broadOffset,filters])}`, async () => {
      const query = `query DiscoverPicks($offset:Int!${filters.length ? ',$taste:books_bool_exp!' : ''}) {
        general:books(where:{canonical_id:{_is_null:true}},${page}) { ${fields} }
        ${filters.length ? `tailored:books(where:$taste,${page}) { ${fields} }` : ''}
      }`;
      const result = await this.query(query, filters.length ? {offset:broadOffset,taste:{canonical_id,_or:filters}} : {offset:broadOffset},
        {allowForbidden:true});
      const tailored = filters.length ? result.tailored : [];
      if (!Array.isArray(result.general) || !Array.isArray(tailored))
        throw new CatalogError(502,'invalid_catalog_response');
      const seen = new Set();
      const candidates = [...result.general.slice(0,discoverPageSize), ...tailored.slice(0,discoverPageSize)]
        .map(recommendationCard).filter(card => card && !seen.has(card.book.id) && seen.add(card.book.id));
      const hasMore = result.general.length > discoverPageSize || tailored.length > discoverPageSize;
      return {candidates,nextOffset:hasMore && broadOffset < 9900 ? broadOffset + discoverPageSize : null};
    });
    const poolIDs = new Set(pool.candidates.map(candidate => candidate.book.id));
    const candidates = [...direct,...broad.candidates.filter(candidate => !poolIDs.has(candidate.book.id))];
    return {candidates,nextOffset:broad.nextOffset == null ? null : pool.candidates.length+broad.nextOffset};
  }

  async searchBooks(input) {
    if (!input || typeof input !== 'object' || Array.isArray(input) ||
        Object.keys(input).some(key => key !== 'query') ||
        typeof input.query !== 'string') throw new CatalogError(400,'invalid_search');
    const query = input.query.trim().slice(0,200);
    if (!query) throw new CatalogError(400,'invalid_search');
    const key = `search:${createHash('sha256').update(query.toLowerCase()).digest('hex')}`;
    return this.cached(key, async () => {
      // Pattern operators (_ilike etc.) are disabled in this API; the
      // dedicated search operation is the supported route.
      const result = await this.query(`query SearchBooks($query:String!) {
        search(query:$query,query_type:"Book",per_page:20,page:1) { results }
      }`, {query});
      const hits = result.search?.results?.hits;
      if (!Array.isArray(hits)) throw new CatalogError(502,'invalid_catalog_response');
      return hits.map(hit => searchCard(hit?.document)).filter(Boolean);
    });
  }
  async preview(input) {
    if (!input || typeof input !== 'object' || Array.isArray(input) ||
        Object.keys(input).length !== 1 || !validCatalogID(input.bookID)) throw new CatalogError(400,'invalid_preview');
    const {bookID} = input;
    return this.cached(`preview:${bookID}`, async () => {
      const result = await this.query(`query BookPreview($id:Int!) {
        books(where:{id:{_eq:$id}},limit:1) {
          id description release_year rating ratings_count cached_tags
          default_cover_edition { pages publisher { name } ${editionLanguage} }
        }
      }`, {id:bookID});
      const book = result.books?.[0];
      if (!book) return null;
      const {description, genres, moods, rating, ratingsCount, publicationYears:{releaseYear}} = metadata(book);
      const language = book.default_cover_edition?.language;
      const edition = book.default_cover_edition;
      return {description, genres, moods, releaseYear, rating, ratingsCount,
        publisher:typeof edition?.publisher?.name === 'string' && edition.publisher.name.trim()
          ? edition.publisher.name.trim().slice(0,300) : null,
        pages:Number.isInteger(edition?.pages) && edition.pages > 0 ? edition.pages : null,
        language:seriesLanguage(language?.code2) || seriesLanguage(language?.code3) || null};
    });
  }
  async relatedBooks(bookID, language) {
    const result = await this.query(`query Discovery($id:Int!,$language:String!) {
      books(where:{id:{_eq:$id}},limit:1) {
        id
        cached_similar_book_ids
        default_cover_edition { ${editionLanguage} }
        contributions(where:{${authorRole}},order_by:{id:asc},limit:5) { author_id }
        book_series(order_by:[{featured:desc},{id:asc}],limit:5) {
          position
          series {
            id name
            book_series(${seriesOrder},limit:${seriesBatchSize}) { ${seriesFields} }
          }
        }
      }
    }`, {id:bookID, language});
    const current = result.books?.[0];
    if (!current) return null;

    const seenSeries = new Set();
    const series = [];
    const currentLanguage = current.default_cover_edition?.language;
    const preferredLanguage = language || seriesLanguage(currentLanguage?.code2) || seriesLanguage(currentLanguage?.code3);
    for (const {series: group, position} of current.book_series ?? []) {
      if (!validCatalogID(group?.id) || typeof group.name !== 'string' || !group.name.trim() ||
          seenSeries.has(group.id)) continue;
      seenSeries.add(group.id);
      const {members} = await this.loadSeriesMembers(group.id, bookID, language, group.book_series ?? []);
      const entries = seriesEntries(members, bookID, preferredLanguage);
      series.push({
        id: group.id,
        name: group.name.slice(0,300),
        currentPosition: Number.isFinite(position) ? position : null,
        entries: entries.slice(0,previewCount),
        nextOffset: entries.length > previewCount ? previewCount : null
      });
    }
    const authors = [...new Set((current.contributions ?? []).map(item => item.author_id).filter(validCatalogID))];
    let authorBooks = [];
    if (authors.length) {
      const editionLanguageFilter = preferredLanguage
        ? {language:{_or:[{code2:{_eq:preferredLanguage}},{code3:{_eq:preferredLanguage}}]}} : {};
      const editionFilter = {...editionLanguageFilter, canonical_id:{_is_null:true}};
      const bookLanguageFilter = preferredLanguage
        ? {_or:[{default_cover_edition:editionLanguageFilter},{editions:editionFilter}]} : {};
      const result = await this.query(`query AuthorBooks($id:Int!,$authors:[Int!]!,$series:[Int!]!,
        $bookLanguage:books_bool_exp!,$editionFilter:editions_bool_exp!) {
        books(where:{
          id:{_neq:$id},canonical_id:{_is_null:true},
          contributions:{author_id:{_in:$authors},${authorRole}},
          _and:[$bookLanguage],
          _not:{book_series:{series_id:{_in:$series}}}
        },order_by:[{users_count:desc_nulls_last},{id:asc}],limit:${previewCount}) {
          ${cardFields}
          default_cover_edition { ${authorEditionFields} }
          matching_editions: editions(where:$editionFilter,${editionOrder},limit:4) { ${authorEditionFields} }
          cover_editions: editions(where:{_and:[$editionFilter,{image_id:{_is_null:false}}]},${editionOrder},limit:3) {
            ${authorEditionFields}
          }
        }
      }`, {id:bookID, authors, series:[...seenSeries], bookLanguage:bookLanguageFilter, editionFilter});
      authorBooks = (result.books ?? []).map(book => authorDiscoveryCard(book, preferredLanguage)).filter(Boolean);
    }
    const similarIDs = [...new Set((Array.isArray(current.cached_similar_book_ids)
      ? current.cached_similar_book_ids : []).filter(validCatalogID))]
      .filter(id => id !== bookID).slice(0, similarBooksCandidateLimit);
    let similarBooks = [];
    if (similarIDs.length) {
      try {
        const result = await this.query(`query SimilarBooks($ids:[Int!]!,$editionFilter:editions_bool_exp!) {
          books(where:{id:{_in:$ids}},limit:${similarBooksCandidateLimit}) {
            ${cardFields}
            default_cover_edition { ${authorEditionFields} }
            matching_editions: editions(where:$editionFilter,${editionOrder},limit:4) { ${authorEditionFields} }
            cover_editions: editions(where:{_and:[$editionFilter,{image_id:{_is_null:false}}]},${editionOrder},limit:3) {
              ${authorEditionFields}
            }
          }
        }`, {ids:similarIDs, editionFilter:{
          ...(preferredLanguage ? {language:{_or:[{code2:{_eq:preferredLanguage}},{code3:{_eq:preferredLanguage}}]}} : {}),
          canonical_id:{_is_null:true}
        }}, {allowForbidden:true});
        const byID = new Map((result.books ?? []).map(record => [record.id, record]));
        similarBooks = similarIDs.map(id => byID.get(id)).filter(Boolean)
          .map(record => authorDiscoveryCard(record, preferredLanguage)).filter(Boolean).slice(0, similarBooksLimit);
      } catch (error) {
        if (error.code !== 'catalog_query_forbidden' && error.code !== 'catalog_query_failed') throw error;
        // Similar books are optional and must never suppress series or author discovery.
      }
    }
    return {bookID:current.id, series, authorBooks, similarBooks};
  }
  async seriesPage(input) {
    if (!input || typeof input !== 'object' || Array.isArray(input) ||
        Object.keys(input).some(key => !['seriesID','offset','bookID','language'].includes(key)) ||
        !validCatalogID(input.seriesID) || !Number.isInteger(input.offset) ||
        input.offset < 0 || input.offset > 10000 ||
        (input.bookID != null && !validCatalogID(input.bookID)) ||
        (input.language != null && !seriesLanguage(input.language))) throw new CatalogError(400,'invalid_series_page');
    const {seriesID, offset, bookID = null} = input;
    const language = seriesLanguage(input.language);
    const entries = await this.cached(`series:${seriesID}:${bookID}:${language}`, async () => {
      const {members, currentLanguage} = await this.loadSeriesMembers(seriesID, bookID, language);
      const preferredLanguage = language || seriesLanguage(currentLanguage?.code2) || seriesLanguage(currentLanguage?.code3);
      return seriesEntries(members, bookID, preferredLanguage);
    });
    const end = offset + seriesPageSize;
    return {entries:entries.slice(offset,end), nextOffset:entries.length > end && end <= 10000 ? end : null};
  }
  async loadSeriesMembers(seriesID, bookID, language, initial) {
    const members = [...(initial ?? [])];
    let currentLanguage;
    let batch = initial;
    while (!batch || batch.length === seriesBatchSize) {
      const offset = members.length;
      const result = await this.query(`query SeriesPage($id:Int!,$offset:Int!,$language:String!,$currentID:Int!) {
        books(where:{id:{_eq:$currentID}},limit:1) { default_cover_edition { ${editionLanguage} } }
        series(where:{id:{_eq:$id}},limit:1) {
          book_series(${seriesOrder},offset:$offset,limit:${seriesBatchSize}) { ${seriesFields} }
        }
      }`, {id:seriesID, offset, language, currentID:!initial && offset === 0 && !language ? bookID ?? 0 : 0});
      batch = result.series?.[0]?.book_series ?? [];
      currentLanguage ??= result.books?.[0]?.default_cover_edition?.language;
      members.push(...batch);
    }
    return {members, currentLanguage};
  }
  async query(query, variables, {allowForbidden = false} = {}) {
    const time = this.now();
    if (!this.userToken) {
      // Shared-token budget, pacing, and block. A connected user's token
      // has its own Hardcover quota, so none of this applies to it.
      if (time < this.blockedUntil) throw new CatalogError(429,'catalog_rate_limit',Math.ceil((this.blockedUntil-time)/1000));
      const day = new Date(time).toISOString().slice(0,10);
      if (this.day !== day) { this.day = day; this.used = 0; }
      this.minute = this.minute.filter(t => t > time-60000);
      if (this.used >= this.dailyLimit) throw new CatalogError(429,'catalog_daily_limit',3600);
      if (this.minute.length >= this.minuteLimit) throw new CatalogError(429,'catalog_rate_limit',60);
      // Reserve before awaiting, so simultaneous requests cannot exceed the process budget.
      this.used += 1; this.minute.push(time);
      const slot = Math.max(time,this.next); this.next = slot+this.interval;
      if (slot > time) await new Promise(resolve => setTimeout(resolve,slot-time));
      if (this.now() < this.blockedUntil) throw new CatalogError(429,'catalog_rate_limit',60);
    }
    let response;
    try {
      response = await this.fetcher('https://api.hardcover.app/v1/graphql', {
        method:'POST', signal:AbortSignal.timeout(20000),
        headers:{'Content-Type':'application/json','Authorization':`Bearer ${this.token.replace(/^Bearer\s+/i,'')}`,
          'User-Agent':'ReadingTrackerMetadata/1.0 (github.com/ninanguyen26/reading_tracker_native)'},
        body:JSON.stringify({query,variables})
      });
    } catch { throw new CatalogError(503,'catalog_unavailable'); }
    if (response.status === 429) {
      const delay = Math.min(86400,Math.max(60,Number(response.headers.get('retry-after')) || 60));
      if (!this.userToken) this.blockedUntil = this.now()+delay*1000;
      throw new CatalogError(429,'catalog_rate_limit',delay);
    }
    if (response.status === 401) {
      if (this.userToken) throw new CatalogError(401,'hardcover_auth');
      // Dead credential: stop hammering the API with it.
      this.blockedUntil = this.now()+900000;
      throw new CatalogError(503,'catalog_authentication');
    }
    if (response.status === 403) {
      // Scoped key refusing this query shape. The credential is fine and
      // other queries still work, so never block the catalog for it.
      // Log Hardcover's actual error value (insufficient_scope,
      // unsupported_operation, request_exceeds_capacity) — codes only,
      // never the query or upstream body beyond that.
      let detail = null;
      try {
        const body = await response.json();
        if (typeof body?.error === 'string') detail = body.error.slice(0,100);
        if (typeof body?.scope === 'string') detail += ` scope=${body.scope.slice(0,100)}`;
      } catch { /* Non-JSON refusal; the status is all we get. */ }
      console.error(JSON.stringify({event:'catalog_forbidden',error:detail}));
      // A connected user's token refused outright is an auth problem the
      // app must surface as reconnect, not generic unavailability. Queries
      // marked allowForbidden keep the fallback path (a narrower query
      // shape may still work with the same token).
      if (this.userToken && !allowForbidden) throw new CatalogError(401,'hardcover_auth');
      throw new CatalogError(503,'catalog_query_forbidden');
    }
    if (!response.ok) throw new CatalogError(503,'catalog_unavailable');
    let envelope;
    try { envelope = await response.json(); } catch { throw new CatalogError(502,'invalid_catalog_response'); }
    if (envelope.errors?.length || !envelope.data) throw new CatalogError(502,'catalog_query_failed');
    return envelope.data;
  }
  async match(value) {
    if (value.isbn) {
      const result = await this.query(`query Edition($isbn:String!) {
        editions(where:{_or:[{isbn_10:{_eq:$isbn}},{isbn_13:{_eq:$isbn}}]},limit:2) {
          id isbn_10 isbn_13 pages release_year publisher { name } book { ${fields} }
        }
      }`,{isbn:value.isbn});
      if (!Array.isArray(result.editions)) throw new CatalogError(502,'invalid_catalog_response');
      const matches = result.editions.filter(e => isbn(e.isbn_10) === value.isbn || isbn(e.isbn_13) === value.isbn);
      if (matches.length > 1) return null;
      if (matches.length === 1) return metadata(matches[0].book,matches[0],value.isbn);
    }
    if (!value.title || !value.author || value.author === 'Unknown author') return null;
    // Match on main title: a subtitle in either record must not break it.
    const mainTitle = value.title.split(':')[0].trim();
    const authors = value.author.split(',').map(normalize);
    const isMatch = b => normalize(String(b.title).split(':')[0]) === normalize(mainTitle) &&
      b.contributions?.some(c => authors.includes(normalize(c.author?.name)));
    const result = await this.query(`query Book($title:String!) {
      books(where:{title:{_eq:$title}},limit:11) { ${fields} }
    }`,{title:mainTitle});
    if (!Array.isArray(result.books)) throw new CatalogError(502,'invalid_catalog_response');
    let matches = result.books.filter(isMatch);
    if (!matches.length) {
      // Exact main title missed (punctuation, alternate title): search,
      // then apply the same title+author filter to candidates.
      const found = await this.query(`query SearchBooks($query:String!) {
        search(query:$query,query_type:"Book",per_page:20,page:1) { results }
      }`,{query:`${mainTitle} ${value.author}`});
      const hits = found.search?.results?.hits ?? [];
      const ids = hits.map(h => Number(h?.document?.id)).filter(id => Number.isInteger(id) && id > 0);
      if (ids.length) {
        const candidates = await this.query(`query Books($ids:[Int!]!) {
          books(where:{id:{_in:$ids}},limit:20) { ${fields} }
        }`,{ids});
        if (Array.isArray(candidates.books)) matches = candidates.books.filter(isMatch);
      }
    }
    if (matches.length === 1) return metadata(matches[0]);
    if (matches.length > 1) {
      // Never guess between equals: only an overwhelming reader count wins.
      const sorted = [...matches].sort((a,b) => (b.users_count ?? 0) - (a.users_count ?? 0));
      if ((sorted[0].users_count ?? 0) >= 10 * Math.max(1, sorted[1].users_count ?? 0)) {
        return metadata(sorted[0]);
      }
    }
    return null;
  }
}
