return {
    base_url = "http://127.0.0.1:1122",
    name = "reader3",
    version = "0.2",
    methods = {
        login = {
            path = "/login",
            method = "POST",
            required_params = {"username", "password"},
            optional_params = {"code", "isLogin", "v"},
            payload = {"username", "password", "code", "isLogin"},
            expected_status = {200}
        },
        getUserConfig = {
            path = "/getUserConfig",
            method = "GET",
            optional_params = {"v"},
            expected_status = {200}
        },
        getChapterList = {
            path = "/getChapterList",
            method = "POST",
            required_params = {"url"},
            optional_params = {"v", "refresh", "bookSource", "bookSourceUrl"},
            payload = {"url", "refresh", "bookSource", "bookSourceUrl"},
            expected_status = {200}
        },
        getBookshelf = {
            path = "/getBookshelf",
            method = "GET",
            optional_params = {"v", "refresh"},
            expected_status = {200}
        },
        getShelfBook = {
            path = "/getShelfBook",
            method = "GET",
            required_params = {"url"},
            optional_params = {"v"},
            expected_status = {200}
        },
        getBookContent = {
            path = "/getBookContent",
            method = "POST",
            required_params = {"url"},
            optional_params = {"v", "index", "chapterUrl", "cache", "refresh", "bookSource", "bookSourceUrl"},
            payload = {"url", "index", "chapterUrl", "cache", "refresh", "bookSource", "bookSourceUrl"},
            expected_status = {200}
        },
        saveBookProgress = {
            path = "/saveBookProgress",
            method = "POST",
            required_params = {"url"},
            optional_params = {"v", "name", "author", "durChapterPos", "durChapterIndex", "durChapterTime",
                               "durChapterTitle", "index"},
            payload = {"name", "author", "durChapterPos", "durChapterIndex", "durChapterTime", "durChapterTitle",
                       "index", "url"},
            expected_status = {200}
        },
        getAvailableBookSource = {
            path = "/getAvailableBookSource",
            method = "POST",
            required_params = {"url"},
            optional_params = {"v", "refresh"},
            payload = {"url", "refresh"},
            expected_status = {200}
        },
        setBookSource = {
            path = "/setBookSource",
            method = "POST",
            required_params = {"bookUrl", "bookSourceUrl", "newUrl"},
            optional_params = {"v"},
            payload = {"bookUrl", "bookSourceUrl", "newUrl"},
            expected_status = {200}
        },
        searchBookSource = {
            path = "/searchBookSource",
            method = "GET",
            required_params = {"url"},
            optional_params = {"v", "bookSourceGroup", "searchSize", "lastIndex"},
            expected_status = {200}
        },
        searchBookMulti = {
            path = "/searchBookMulti",
            method = "GET",
            required_params = {"key"},
            optional_params = {"v", "bookSourceGroup", "concurrentCount", "lastIndex", "searchSize", "bookSourceUrl"},
            expected_status = {200}
        },
        getBookSources = {
            path = "/getBookSources",
            method = "GET",
            optional_params = {"v", "simple"},
            expected_status = {200}
        },
        searchBook = {
            path = "/searchBook",
            method = "GET",
            required_params = {"key"},
            optional_params = {"v", "bookSourceUrl", "bookSourceGroup", "concurrentCount", "lastIndex", "page"},
            expected_status = {200}
        },
        getBookInfo = {
            path = "/getBookInfo",
            method = "POST",
            required_params = {"url"},
            optional_params = {"v", "bookSourceUrl"},
            payload = {"bookSourceUrl", "url"},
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
        getTxtTocRules = {
            path = "/getTxtTocRules",
            method = "GET",
            optional_params = {"v"},
            expected_status = {200}
        },
        getReplaceRules = {
            path = "/getReplaceRules",
            method = "GET",
            optional_params = {"v"},
            expected_status = {200}
        },
        exploreBook = {
            path = "/exploreBook",
            method = "POST",
            required_params = {"bookSourceUrl", "ruleFindUrl"},
            optional_params = {"v", "page"},
            payload = {"bookSourceUrl", "ruleFindUrl", "page"},
            expected_status = {200}
        },
        getBookSource = {
            path = "/getBookSource",
            method = "POST",
            required_params = {"bookSourceUrl"},
            optional_params = {"v"},
            payload = {"bookSourceUrl"},
            expected_status = {200}
        },
    }
}
