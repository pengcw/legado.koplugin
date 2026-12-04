return {
    base_url = "http://127.0.0.1:1122",
    name = "qread",
    version = "0.2",
    methods = {
        login = {
            path = "/login",
            method = "POST",
            required_params = {"username", "password", "model"},
            payload = {"username", "password", "model"},
            form_payload = true,
            expected_status = {200}
        },
        getBookshelfPage = {
            path = "/getBookshelfPage",
            method = "POST",
            required_params = {"oldmd5"},
            payload = {"oldmd5"},
            form_payload = true,
            expected_status = {200}
        },
        getgroupNew = {
            path = "/getgroupNew",
            method = "POST",
            required_params = {"md5"},
            payload = {"md5"},
            form_payload = true,
            expected_status = {200}
        },
        getBookshelfNew = {
            path = "/getBookshelfNew",
            method = "POST",
            required_params = {"md5", "page"},
            payload = {"md5", "page"},
            form_payload = true,
            expected_status = {200}
        },
        getChapterListNew = {
            path = "/getChapterListNew",
            method = "POST",
            required_params = {"url"},
            optional_params = {"needRefresh", "useReplaceRule", "bookSourceUrl", "bookname"},
            payload = {"needRefresh", "useReplaceRule", "bookSourceUrl", "url", "bookname"},
            form_payload = true,
            expected_status = {200}
        },
        getBookContentNew = {
            path = "/getBookContentNew",
            method = "POST",
            required_params = {"url"},
            optional_params = {"index", "bookSourceUrl", "useReplaceRule", "bookname", "type", "needRefresh"},
            payload = {"index", "url", "bookSourceUrl", "useReplaceRule", "bookname", "type", "needRefresh"},
            form_payload = true,
            expected_status = {200}
        },
        getBookSourcesPage = {
            path = "/getBookSourcesPage",
            method = "POST",
            required_params = {"oldmd5"},
            payload = {"oldmd5"},
            form_payload = true,
            expected_status = {200}
        },
        getBookSourcesNew = {
            path = "/getBookSourcesNew",
            method = "POST",
            required_params = {"md5", "page"},
            payload = {"md5", "page"},
            form_payload = true,
            expected_status = {200}
        },
        getBookSourceJson = {
            path = "/getbookSourcejson",
            method = "POST",
            required_payload = true,
            expected_status = {200}
        },
        refreshBook = {
            path = "/refreshBook",
            method = "POST",
            required_params = {"bookurl"},
            payload = {"bookurl"},
            form_payload = true,
            expected_status = {200}
        },
        getBookshelf = {
            path = "/getBookshelf",
            method = "POST",
            required_params = {"version"},
            payload = {"version"},
            form_payload = true,
            expected_status = {200}
        },
        getChapterList = {
            path = "/getChapterList",
            method = "POST",
            required_params = {"url"},
            optional_params = {"bookSourceUrl"},
            payload = {"bookSourceUrl", "url"},
            form_payload = true,
            expected_status = {200}
        },
        getBookContent = {
            path = "/getBookContent",
            method = "POST",
            required_params = {"url"},
            optional_params = {"index", "bookSourceUrl", "type"},
            payload = {"type", "index", "url", "bookSourceUrl"},
            form_payload = true,
            expected_status = {200}
        },
        getBookSources = {
            path = "/getBookSources",
            method = "POST",
            required_params = {"isall"},
            payload = {"isall"},
            form_payload = true,
            expected_status = {200}
        },
        searchBook = {
            path = "/searchBook",
            method = "POST",
            required_params = {"key", "bookSourceUrl"},
            optional_params = {"page"},
            payload = {"key", "bookSourceUrl", "page"},
            form_payload = true,
            expected_status = {200}
        },
        urlsaveBook = {
            path = "/urlsaveBook",
            method = "POST",
            required_params = {"url"},
            payload = {"url"},
            form_payload = true,
            expected_status = {200}
        },
        setBookSource = {
            path = "/setBookSource",
            method = "POST",
            required_params = {"bookUrl", "newUrl"},
            optional_params = {"bookSourceUrl", "v"},
            payload = {"bookUrl", "bookSourceUrl", "newUrl"},
            form_payload = true,
            expected_status = {200}
        },
        saveBook = {
            path = "/saveBook",
            method = "POST",
            required_params = {"bookUrl", "name"},
            optional_params = {"author", "origin", "originName", "originOrder", "durChapterIndex", "durChapterPos",
                               "durChapterTime", "durChapterTitle", "wordCount", "intro", "totalChapterNum", "kind",
                               "type"},
            payload = {"name", "author", "bookUrl", "origin", "originName", "originOrder", "durChapterIndex",
                       "durChapterPos", "durChapterTime", "durChapterTitle", "wordCount", "intro", "totalChapterNum",
                       "kind", "type"},
            unattended_params = true,
            form_payload = true,
            expected_status = {200}
        },
        deleteBook = {
            path = "/deleteBook",
            method = "POST",
            required_params = {"bookUrl"},
            optional_params = {"name", "author", "origin", "originName", "originOrder", "durChapterIndex",
                               "durChapterPos", "durChapterTime", "durChapterTitle", "wordCount", "intro",
                               "totalChapterNum", "kind", "type"},
            payload = {"name", "author", "bookUrl", "origin", "originName", "originOrder", "durChapterIndex",
                       "durChapterPos", "durChapterTime", "durChapterTitle", "wordCount", "intro", "totalChapterNum",
                       "kind", "type"},
            unattended_params = true,
            form_payload = true,
            expected_status = {200}
        },
        saveBookProgress = {
            path = "/saveBookProgress",
            method = "POST",
            required_params = {"url"},
            optional_params = {"index", "title", "pos"},
            payload = {"index", "url", "title", "pos"},
            form_payload = true,
            expected_status = {200}
        },
        fetchBookContent = {
            path = "/fetchBookContent",
            method = "POST",
            required_params = {"url"},
            optional_params = {"index"},
            payload = {"url", "index"},
            form_payload = true,
            expected_status = {200}
        },
        getBookinfo = {
            path = "/getBookinfo2",
            method = "POST",
            required_params = {"url"},
            payload = {"url"},
            form_payload = true,
            expected_status = {200}
        },
        exploreBook = {
            path = "/exploreBook",
            method = "POST",
            required_params = {"bookSourceUrl", "ruleFindUrl"},
            optional_params = {"page", "v"},
            payload = {"bookSourceUrl", "ruleFindUrl", "page"},
            form_payload = true,
            expected_status = {200}
        },
        getBookSourcesExploreUrl = {
            path = "/getBookSourcesExploreUrl",
            method = "POST",
            required_params = {"bookSourceUrl"},
            optional_params = {"v", "need"},
            payload = {"bookSourceUrl", "need"},
            form_payload = true,
            expected_status = {200}
        },
        getReplaceRulesPage = {
            path = "/getReplaceRulesPage",
            method = "GET",
            optional_params = {"v"},
            expected_status = {200}
        },
        getReplaceRulesNew = {
            path = "/getReplaceRulesNew",
            method = "GET",
            required_params = {"page"},
            optional_params = {"md5", "v"},
            expected_status = {200}
        },
    }
}
