// A compilation/signature fixture only. It does not publish preferences,
// register extensions, launch Finder, or implement the main Harborleaf app.
@main
enum CompileHost {
    static func main() { print("Harborleaf Finder compile-only host fixture") }
}
