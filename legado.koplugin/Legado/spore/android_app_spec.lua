return {
    base_url = "http://127.0.0.1:1122",
    name = "android_app",
    version = "0.2",
    methods = {
        getChapterList = {
            path = "/getChapterList",
            method = "GET",
            required_params = {"url"},
            optional_params = {"v"},
            expected_status = {200}
        },
        refreshToc = {
            path = "/refreshToc",
            method = "GET",
            required_params = {"url"},
            optional_params = {"v"},
            expected_status = {200}
        },
        getBookshelf = {
            path = "/getBookshelf",
            method = "GET",
            optional_params = {"v", "refresh"},
            expected_status = {200}
        },
        getBookSources = {
            path = "/getBookSources",
            method = "GET",
            optional_params = {"v"},
            expected_status = {200}
        },
        getBookSource = {
            path = "/getBookSource",
            method = "GET",
            required_params = {"url"},
            optional_params = {"v"},
            expected_status = {200}
        },
        getBookContent = {
            path = "/getBookContent",
            method = "GET",
            required_params = {"url", "index"},
            optional_params = {"v", "cache", "refresh"},
            expected_status = {200}
        },
        saveBookProgress = {
            path = "/saveBookProgress",
            method = "POST",
            required_params = {"name", "url"},
            optional_params = {"v", "author", "durChapterPos", "durChapterIndex", "durChapterTime",
                               "durChapterTitle", "index"},
            payload = {"name", "author", "durChapterPos", "durChapterIndex", "durChapterTime", "durChapterTitle",
                       "index", "url"},
            expected_status = {200}
        },
        saveBook = {
            path = "/saveBook",
            method = "POST",
            required_params = {"bookUrl", "origin"},
            optional_params = {"v", "name", "author", "originName", "originOrder", "durChapterIndex", "durChapterPos",
                               "durChapterTime", "durChapterTitle", "wordCount", "intro", "totalChapterNum", "kind",
                               "type"},
            payload = {"name", "author", "bookUrl", "origin", "originName", "originOrder", "durChapterIndex",
                       "durChapterPos", "durChapterTime", "durChapterTitle", "wordCount", "intro", "totalChapterNum",
                       "kind", "type"},
            unattended_params = true,
            expected_status = {200}
        },
        deleteBook = {
            path = "/deleteBook",
            method = "POST",
            required_params = {"bookUrl", "origin"},
            optional_params = {"v", "name", "author", "originName", "originOrder", "durChapterIndex", "durChapterPos",
                               "durChapterTime", "durChapterTitle", "wordCount", "intro", "totalChapterNum", "kind",
                               "type"},
            payload = {"name", "author", "bookUrl", "origin", "originName", "originOrder", "durChapterIndex",
                       "durChapterPos", "durChapterTime", "durChapterTitle", "wordCount", "intro", "totalChapterNum",
                       "kind", "type"},
            unattended_params = true,
            expected_status = {200}
        },
        getReplaceRules = {
            path = "/getReplaceRules",
            method = "GET",
            optional_params = {"v"},
            expected_status = {200}
        },
    }
}
