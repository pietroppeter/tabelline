## Downloads the raw sources of the islands story into a folder (nothing here is committed):
##
##   nim r -d:ssl fetch.nim <raw dir>
##
## Hosts: en.wikipedia.org (wikitext, `action=raw`), query.wikidata.org (SPARQL, CSV),
## osmdata.openstreetmap.de (OpenStreetMap's land polygons), www.marineregions.org (the IHO's
## seas), raw.githubusercontent.com (Natural Earth's countries) and overpass.kumi.systems (OpenStreetMap's
## harbour works). A file already in the folder is not downloaded
## again, so a run that stops can be started again. Standard library only.
import std/[httpclient, uri, net, sequtils, json]
import common

let raw = if paramCount() >= 1: paramStr(1) else: "raw"
createDir(raw / "wiki")

proc client(): HttpClient =
  ## A client through the proxy in HTTPS_PROXY, when there is one.
  let proxy = getEnv("HTTPS_PROXY")
  newHttpClient(userAgent = "tabelline-docs/0.2 (islands story)", timeout = 120_000,
                proxy = if proxy.len > 0: newProxy(proxy) else: nil)

proc save(path, url: string, body = "", accept = "") =
  ## Writes `url` (POSTed with `body` when there is one) to `path`, unless it is already there.
  if fileExists(path): return
  let c = client()
  defer: c.close()
  if accept.len > 0: c.headers["Accept"] = accept
  var tries = 0
  while true:
    try:
      let r = if body.len > 0:
                c.headers["Content-Type"] = "application/x-www-form-urlencoded"
                c.request(url, HttpPost, body)
              else: c.request(url)
      if r.status.startsWith("404"):   # a red link: no page
        writeFile(path, ""); return
      if r.status.startsWith("429"):   # too many requests: wait a minute, then try again
        inc tries
        if tries >= 20: raise newException(IOError, r.status & " " & url)
        sleep 60_000
        continue
      if not r.status.startsWith("200"): raise newException(IOError, r.status & " " & url)
      writeFile(path, r.body)
      echo "  ", path.extractFilename, " ", r.body.len, " bytes"
      sleep 1500   # Wikipedia limits how fast a client reads
      return
    except IOError, OSError, HttpRequestError, TimeoutError:
      inc tries
      if tries >= 4: raise
      sleep 5000 * tries

proc wiki(title: string): string =
  ## The wikitext of a Wikipedia page, saved as wiki/<title>.wiki.
  let path = raw / "wiki" / title.replace(' ', '_').replace('/', '_') & ".wiki"
  save(path, "https://en.wikipedia.org/w/index.php?title=" & encodeUrl(title.replace(' ', '_')) & "&action=raw")
  readFile(path)

proc redirect(text: string): string =
  ## The page a redirect leads to, or "".
  var target: array[1, string]
  if text.startsWith("#REDIRECT") and text.find(re"\[\[([^\]|#]+)", target) >= 0: target[0].strip else: ""

proc page(title: string): string =
  ## The wikitext of a page, following its redirects.
  result = wiki(title)
  if redirect(result).len > 0: result = page(redirect(result))

proc sparql(name, query: string) =
  ## A Wikidata query, as CSV, saved as <name>.csv; its text is kept beside it, <name>.rq.
  writeFile(raw / name & ".rq", query)
  save(raw / name & ".csv", "https://query.wikidata.org/sparql", "query=" & encodeUrl(query), "text/csv")

# ------------------------------------------------------------------ 1. the list of islands

let rows = listRows(wiki("List of islands in the Mediterranean"))
let titles = rows.mapIt(it.title)
echo titles.len, " islands in the list, ", rows.countIt(it.isMain), " main ones"

# ------------------------------------------------------------------ 2. Wikidata

proc valuesOf(ts: openArray[string]): string =
  for t in ts: result.add "\"" & t.replace("\"", "\\\"") & "\"@en "

# Wikidata knows a page by its title, not by its redirects: first the titles it knows, then the
# others are followed on Wikipedia to the page they redirect to (redirects.csv).
sparql "wd_sitelinks", """
SELECT ?title ?item WHERE {
  VALUES ?title { $1 }
  ?article schema:about ?item; schema:isPartOf <https://en.wikipedia.org/>; schema:name ?title.
}""" % valuesOf(titles)
var known: seq[string]
for line in readFile(raw / "wd_sitelinks.csv").splitLines[1 .. ^1]:
  if line.len > 0: known.add line.rsplit(',', 1)[0].strip(chars = {'"'})
var pages: seq[string]
var redirects = @["title,page"]
for t in titles:
  if t in known: pages.add t; continue
  let to = redirect(wiki(t))
  let p = if to.len > 0: to else: t
  pages.add p
  redirects.add "\"" & t & "\",\"" & p & "\""
writeFile(raw / "redirects.csv", redirects.join("\n") & "\n")
let values = @[valuesOf(pages)]
let island = """
  VALUES ?title { $1 }
  ?article schema:about ?item; schema:isPartOf <https://en.wikipedia.org/>; schema:name ?title.""" % values.join(" ")

# Each island: its coordinates, highest point, archipelago and name in its own language.
sparql "wd_islands", """
SELECT ?title ?item ?coord ?elevation ?archipelagoLabel ?native WHERE {""" & island & """
  OPTIONAL { ?item wdt:P625 ?coord }
  OPTIONAL { ?item wdt:P2044 ?elevation }
  OPTIONAL { ?item wdt:P361 ?archipelago . ?archipelago wdt:P31/wdt:P279* wd:Q33837 }
  OPTIONAL { ?item wdt:P1705 ?native }
  SERVICE wikibase:label { bd:serviceParam wikibase:language "en". }
}"""

# Each island's highest point (P610) and its elevation: an island's own elevation (P2044) is
# sometimes another height (Sardinia's is 384 m, its highest point 1,834 m).
sparql "wd_peaks", """
SELECT ?title ?peak ?peakLabel ?elevation WHERE {""" & island & """
  ?item wdt:P610 ?peak . ?peak wdt:P2044 ?elevation .
  SERVICE wikibase:label { bd:serviceParam wikibase:language "en". }
}"""

# The waters each island is in or next to (P206): the Aegean, the Tyrrhenian, a gulf, a strait.
sparql "wd_waters", """
SELECT ?title ?item ?water ?waterLabel ?parent ?parentLabel WHERE {""" & island & """
  ?item wdt:P206 ?water .
  OPTIONAL { ?water wdt:P361 ?parent }
  SERVICE wikibase:label { bd:serviceParam wikibase:language "en". }
}"""

# Each island's name in Italian, for the Italian page.
sparql "wd_italian", """
SELECT ?title ?item ?italian WHERE {""" & island & """
  OPTIONAL { ?item rdfs:label ?italian . FILTER(LANG(?italian) = "it") }
}"""

# Each island's population, every time it was counted.
sparql "wd_population", """
SELECT ?title ?item ?population ?date ?precision WHERE {""" & island & """
  ?item p:P1082 ?st . ?st ps:P1082 ?population .
  OPTIONAL { ?st pqv:P585 ?t . ?t wikibase:timeValue ?date; wikibase:timePrecision ?precision }
}"""

# The World Heritage Sites around the Mediterranean, with their coordinates and year of listing.
sparql "wd_heritage", """
SELECT ?site ?siteLabel ?whsId ?coord ?listed WHERE {
  ?site wdt:P757 ?whsId; p:P625 ?cst . ?cst ps:P625 ?coord ; psv:P625 [ wikibase:geoLatitude ?lat; wikibase:geoLongitude ?lon ] .
  FILTER(?lat > 30 && ?lat < 46.5 && ?lon > -6 && ?lon < 37)
  OPTIONAL { ?site p:P1435 ?h . ?h ps:P1435 wd:Q9259 . ?h pq:P580 ?listed }
  SERVICE wikibase:label { bd:serviceParam wikibase:language "en". }
}"""

# The airports around the Mediterranean that have an IATA code.
sparql "wd_airports", """
SELECT ?airport ?airportLabel ?iata ?coord WHERE {
  ?airport wdt:P238 ?iata; p:P625 ?cst . ?cst ps:P625 ?coord ; psv:P625 [ wikibase:geoLatitude ?lat; wikibase:geoLongitude ?lon ] .
  FILTER(?lat > 30 && ?lat < 46.5 && ?lon > -6 && ?lon < 37)
  SERVICE wikibase:label { bd:serviceParam wikibase:language "en". }
}"""

# Their passengers, every count Wikidata has (by year, by month, from several sources).
sparql "wd_passengers", """
SELECT ?iata ?passengers ?date ?precision WHERE {
  ?airport wdt:P238 ?iata; p:P625 ?cst . ?cst psv:P625 [ wikibase:geoLatitude ?lat; wikibase:geoLongitude ?lon ] .
  FILTER(?lat > 30 && ?lat < 46.5 && ?lon > -6 && ?lon < 37)
  ?airport p:P3872 ?st . ?st ps:P3872 ?passengers ; pqv:P585 ?t . ?t wikibase:timeValue ?date; wikibase:timePrecision ?precision .
}"""

# ------------------------------------------------------------------ 3. Wikipedia

# The regions' unemployment and GDP: Eurostat's figures, as Wikipedia lists them.
discard wiki("List of European regions by unemployment rate")
discard wiki("List of European Union regions by GDP")

# The climate of the main islands: the weather box of the island's main town, of the island, or
# of the closest page that has one (`climateAlso`).
for r in rows:
  if not r.isMain: continue
  discard page(r.title)
  if r.town != r.title: discard page(r.town)
for (isl, other) in climateAlso: discard page(other)

# ------------------------------------------------------------- 4. OpenStreetMap's land

# The land polygons of OpenStreetMap (ODbL), as osmdata.openstreetmap.de builds them every day:
# one shapefile of the world in longitude and latitude, 900 MB zipped, 1.3 GB unzipped. Only the
# .shp and its index .shx are kept; `unzip` is the one tool outside Nim this needs.
const land = "https://osmdata.openstreetmap.de/download/land-polygons-complete-4326.zip"
createDir(raw / "osm")
if not fileExists(raw / "osm" / "land_polygons.shp"):
  let zip = raw / "osm" / "land.zip"
  if not fileExists(zip):
    let c = client()
    c.downloadFile(land, zip)
    c.close()
  if execShellCmd("unzip -o -j -q " & zip.quoteShell & " '*/land_polygons.shp' '*/land_polygons.shx' -d " &
                  (raw / "osm").quoteShell) != 0:
    quit "unzip failed on " & zip
  removeFile(zip)
  echo "  land_polygons.shp ", getFileSize(raw / "osm" / "land_polygons.shp"), " bytes"
# ------------------------------------------------------------- 5. every island, the seas

# Every island around the sea that Wikidata knows (an island or a kind of island, with a place in
# the box of the Mediterranean), with its people, to count every island by country.
sparql "wd_all_islands", """
SELECT ?item ?coord ?population WHERE {
  SERVICE wikibase:box {
    ?item wdt:P625 ?coord.
    bd:serviceParam wikibase:cornerSouthWest "Point(-6 30)"^^geo:wktLiteral.
    bd:serviceParam wikibase:cornerNorthEast "Point(37 46.5)"^^geo:wktLiteral.
  }
  ?item wdt:P31/wdt:P279* wd:Q23442.
  OPTIONAL { ?item wdt:P1082 ?population. }
}"""

# The countries of Natural Earth (public domain), 1:10 million, as GeoJSON from its repository.
createDir(raw / "ne")
save(raw / "ne" / "ne_10m_admin_0_countries.geojson",
     "https://raw.githubusercontent.com/nvkelso/natural-earth-vector/master/geojson/ne_10m_admin_0_countries.geojson")

# The seas of the Mediterranean as the IHO draws them (Limits of Oceans and Seas, 1953), from
# Marine Regions (CC BY 4.0): each sea's record by its name, then its outline as WKT.
createDir(raw / "iho")
for sea in ihoSeas:
  let rec = raw / "iho" / sea.replace(' ', '_') & ".json"
  save(rec, "https://www.marineregions.org/rest/getGazetteerRecordsByName.json/" & encodeUrl(sea).replace("+", "%20") & "/?like=false")
  for r in parseJson(readFile(rec)):
    if r["placeType"].getStr == "IHO Sea Area":
      save(raw / "iho" / sea.replace(' ', '_') & ".jsonld",
           "https://www.marineregions.org/rest/getGazetteerGeometries.jsonld/" & $r["MRGID"].getInt & "/")
# ------------------------------------------------------------- 6. harbour works

# Some of OpenStreetMap's land polygons in the sea are harbour works, not islands: a breakwater
# that stands apart from the shore is drawn with a coastline, so it is a polygon of its own.
# extract.nim finds them with the breakwaters, piers, groynes, quays and dykes that OpenStreetMap
# draws, from the Overpass API, in strips of 4 degrees.
createDir(raw / "overpass")
const works = "way[\"man_made\"~\"^(breakwater|pier|groyne|quay|dyke)$\"]"
for west in countup(-6, 34, 4):
  let path = raw / "overpass" / "works_" & $west & ".json"
  let q = "[out:json][timeout:500];" & works & "(30," & $west & ",46.5," & $(west + 4) & ");out tags geom;"
  for attempt in 1 .. 8:   # a busy server answers with an error page: wait and ask again
    try: save(path, "https://overpass.kumi.systems/api/interpreter", "data=" & encodeUrl(q))
    except IOError, OSError, HttpRequestError, TimeoutError: discard
    if fileExists(path) and readFile(path).startsWith("{"): break
    if fileExists(path): removeFile(path)
    sleep 30_000 * attempt
  if not fileExists(path): quit "Overpass did not answer for " & path
echo "done"
