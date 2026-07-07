local _ = require("gettext")
return {
    name = "metafetch",
    fullname = _("Metadata fetcher"),
    description = _([[Downloads book metadata (title, authors, series, synopsis) and covers from Google Books and Open Library, and writes them directly into EPUB files. Can watch a folder and fetch metadata automatically for newly added books.]]),
}
