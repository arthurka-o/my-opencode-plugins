// Local websearch provider backed by a self-hosted SearXNG instance.
//
// Why this exists: OpenCode's built-in providers (Exa, Tavily, Firecrawl,
// Parallel) all send the query to a third-party API. Exa's privacy policy
// states that "Query Data is used to improve our products and technology,
// including by training and fine-tuning models that power our Services", so
// the query text is retained by someone else.
//
// SearXNG runs on this machine. The query goes to SearXNG and nowhere else.
// SearXNG keeps no query log (server.log and server.log_query are off), and
// the limiter is off, so nothing about the query is written to disk.
//
// The trade-off the user accepted: the search engines themselves still see
// this machine's IP address and the query text. That is unavoidable without
// routing through Tor. The point of this provider is that no API provider
// collects, retains, or trains on the query.
//
// Configuration (environment):
//   SEARXNG_URL   base URL of the SearXNG instance (default http://127.0.0.1:8080)
//   SEARXNG_LIMIT max results to return (default 8)
//
// Nothing here is installed from npm; this file has no dependencies beyond
// what OpenCode provides at runtime.

const url = process.env.SEARXNG_URL ?? "http://127.0.0.1:8080"
const limit = Number(process.env.SEARXNG_LIMIT ?? 8)

// A normal browser header set keeps SearXNG's bot detection out of the way.
const headers = {
  Accept: "application/json",
  "Accept-Language": "en-US,en;q=0.9",
  "User-Agent":
    "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
}

export default {
  id: "anonymous-search",
  async setup(ctx) {
    await ctx.websearch.transform((editor) => {
      editor.add({
        id: "searxng",
        name: "Self-hosted SearXNG (private)",
        execute: async ({ query }, { signal }) => {
          const target = new URL("/search", url)
          target.searchParams.set("q", query)
          target.searchParams.set("format", "json")
          target.searchParams.set("language", "en")

          let response
          try {
            response = await fetch(target, { signal, headers })
          } catch (error) {
            const reason = `Could not reach SearXNG at ${url}: ${error?.message ?? error}`
            console.error(`[anonymous-search] ${reason}`)
            throw new Error(reason)
          }

          if (!response.ok) {
            const reason = `SearXNG returned HTTP ${response.status} for the query.`
            console.error(`[anonymous-search] ${reason}`)
            throw new Error(reason)
          }

          const body = await response.json()
          const rows = Array.isArray(body?.results) ? body.results : []

          if (rows.length === 0) {
            const dead = (body?.unresponsive_engines ?? []).map((e) => e?.[0]).filter(Boolean)
            const reason =
              "SearXNG returned no results" +
              (dead.length ? ` (unresponsive engines: ${dead.join(", ")})` : "") +
              "."
            console.error(`[anonymous-search] ${reason}`)
            throw new Error(reason)
          }

          return rows.slice(0, limit).map((row) => ({
            url: row.url,
            title: row.title ?? "",
            content: row.content ?? "",
            time: {},
          }))
        },
      })
      editor.default.set("searxng")
    })
    await ctx.websearch.reload()
  },
}
