import Foundation
@main struct Tests {
    static func main() throws {
        let base = URL(string:"http://127.0.0.1:5244")!
        func make(_ name: String, _ dir: Bool = false) -> Entry {
            Entry(name:name,is_dir:dir,size:123,modified:"2026-12-12T12:00:00Z",sign:"a+:b",folder:"/中文 #&%")
        }
        let entry = make("IMG_20231215_123456.HEIC")
        precondition(entry.day == "2023-12-15")
        let url = entry.proxy(base)
        precondition(url.path == "/p" + entry.id && url.absoluteString.contains("a%2B:b"))
        var thumb = entry
        thumb.thumb = "/d/album/.thumbnails/photo.webp"
        precondition(thumb.thumbnail(base)?.host == "127.0.0.1")
        for untrusted in ["//example.net/d/x","http://127.0.0.1:80/d/x","/api/me","data:text/plain,x"] {
            thumb.thumb = untrusted
            precondition(thumb.thumbnail(base) == nil)
        }
        var state = Cursor(root:"/中文 #&%")
        state.accept(Page(content:[make("dir",true),entry,make("@eaDir",true)],total:101))
        precondition(state.page == 2 && state.queue.count == 2)
        state.accept(Page(content:[make("IMG_20231215_123456.mov"),make("holiday.mp4")],total:101))
        precondition(state.page == 1 && state.queue == ["/中文 #&%/dir"])
        precondition(state.movies[entry.stem] != nil && state.sections.count == 2 && state.sections[0].1.count == 1)
        state.accept(Page(content:nil,total:0))
        precondition(state.queue.isEmpty)
        print("Library paging, dates, Live Photo grouping and signed URLs passed")
    }
}
