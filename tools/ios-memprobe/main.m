// iOS memory probe for the rexglue guest layout (src/system/xmemory.cpp).
// Logs what the app gets from iOS and whether the 4.5 GB guest arena fits:
//   1. os_proc_available_memory and TASK_VM_INFO at launch.
//   2. Whether shm_open works in the sandbox (the macOS backing).
//   3. Plan A: one named memory entry of 0x120000000 bytes, one contiguous
//      PROT_NONE reservation of the same size, and every guest view mapped
//      inside it with vm_map(VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE).
//      Aliases are checked by writing through one view and reading another.
//   4. Plan B: a 4 GB reservation plus a separate 512 MB physical one.
//   5. The largest contiguous PROT_NONE reservation, by binary search.
//   6. Committing 512 MB of guest memory and the footprint afterwards.
// Output: the screen and Documents/memprobe.log (Files app, "On My iPhone").

#import <UIKit/UIKit.h>

#include <errno.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <os/proc.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/sysctl.h>
#include <unistd.h>

static NSMutableString* gLog;

static void logf_(const char* fmt, ...) __attribute__((format(printf, 1, 2)));
static void logf_(const char* fmt, ...)
{
    char    line[512];
    va_list args;
    va_start(args, fmt);
    vsnprintf(line, sizeof(line), fmt, args);
    va_end(args);
    [gLog appendFormat:@"%s\n", line];
    NSLog(@"memprobe: %s", line);
}

static double gib(uint64_t bytes) { return (double)bytes / (1024.0 * 1024.0 * 1024.0); }

static void logVmInfo(const char* when)
{
    task_vm_info_data_t    info  = {};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS)
    {
        logf_("[%s] TASK_VM_INFO failed", when);
        return;
    }
    logf_("[%s] available=%.2f GiB footprint=%.1f MiB virtual=%.2f GiB limit_remaining=%.2f GiB",
          when, gib(os_proc_available_memory()), (double)info.phys_footprint / (1024.0 * 1024.0),
          gib(info.virtual_size), gib(info.limit_bytes_remaining));
}

// The view table from xmemory.cpp: guest range and offset into the backing.
static const struct
{
    uint64_t start, end, offset;
} kViews[] = {
    { 0x00000000, 0x3FFFFFFF, 0x000000000 },  { 0x40000000, 0x7EFFFFFF, 0x040000000 },
    { 0x7F000000, 0x7FFFFFFF, 0x100000000 },  { 0x80000000, 0x8FFFFFFF, 0x080000000 },
    { 0x90000000, 0x9FFFFFFF, 0x080000000 },  { 0xA0000000, 0xBFFFFFFF, 0x100000000 },
    { 0xC0000000, 0xDFFFFFFF, 0x100000000 },  { 0xE0000000, 0xFFFFFFFF, 0x100001000 },
    { 0x100000000, 0x11FFFFFFF, 0x100000000 },
};
static const uint64_t kArenaSize = 0x120000000ull;

static mach_port_t makeEntry(uint64_t size)
{
    memory_object_size_t entrySize = size;
    mach_port_t          entry     = MACH_PORT_NULL;
    kern_return_t kr = mach_make_memory_entry_64(mach_task_self(), &entrySize, 0,
                                                 MAP_MEM_NAMED_CREATE | VM_PROT_READ | VM_PROT_WRITE, &entry,
                                                 MACH_PORT_NULL);
    if (kr != KERN_SUCCESS)
    {
        logf_("  mach_make_memory_entry_64(%.2f GiB) failed: %s", gib(size), mach_error_string(kr));
        return MACH_PORT_NULL;
    }
    logf_("  memory entry %.2f GiB ok", gib(entrySize));
    return entry;
}

static uint8_t* reserve(uint64_t size)
{
    void* base = mmap(NULL, size, PROT_NONE, MAP_PRIVATE | MAP_ANON | MAP_NORESERVE, -1, 0);
    return base == MAP_FAILED ? NULL : (uint8_t*)base;
}

static bool mapView(mach_port_t entry, uint8_t* at, uint64_t size, uint64_t offset)
{
    const uint64_t    page    = (uint64_t)getpagesize();
    // mach/mach_vm.h is unsupported in the iOS SDK; vm_map is 64-bit on arm64.
    vm_address_t  address = (vm_address_t)at;
    kern_return_t kr      = vm_map(mach_task_self(), &address, (vm_size_t)size, 0, VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE,
                                   entry, (vm_offset_t)(offset & ~(page - 1)), FALSE, VM_PROT_READ | VM_PROT_WRITE,
                                   VM_PROT_READ | VM_PROT_WRITE, VM_INHERIT_NONE);
    if (kr != KERN_SUCCESS || address != (vm_address_t)at)
    {
        logf_("  vm_map at 0x%llx size 0x%llx offset 0x%llx failed: %s", (unsigned long long)(uintptr_t)at,
              (unsigned long long)size, (unsigned long long)offset, mach_error_string(kr));
        return false;
    }
    return true;
}

static bool checkAlias(uint8_t* base, uint64_t a, uint64_t b, const char* name)
{
    volatile uint32_t* pa = (volatile uint32_t*)(base + a);
    volatile uint32_t* pb = (volatile uint32_t*)(base + b);
    *pa                   = 0xC1F00D00u ^ (uint32_t)a;
    bool ok               = *pb == *pa;
    logf_("  alias %-28s %s", name, ok ? "ok" : "MISMATCH");
    return ok;
}

static void probeShm(void)
{
    char name[64];
    snprintf(name, sizeof(name), "/rexprobe.%d", getpid());
    int fd = shm_open(name, O_RDWR | O_CREAT | O_EXCL, 0600);
    if (fd < 0)
    {
        logf_("shm_open: denied (%s)", strerror(errno));
        return;
    }
    int truncated = ftruncate(fd, (off_t)kArenaSize);
    logf_("shm_open: ok, ftruncate 4.5 GiB %s", truncated == 0 ? "ok" : strerror(errno));
    close(fd);
    shm_unlink(name);
}

// Plan A: the SDK layout as it is, backed by a memory entry instead of shm.
static bool planA(bool commit)
{
    logf_("Plan A: one 0x%llx reservation with every view inside", (unsigned long long)kArenaSize);
    mach_port_t entry = makeEntry(kArenaSize);
    if (entry == MACH_PORT_NULL)
    {
        return false;
    }
    uint8_t* base = reserve(kArenaSize);
    if (!base)
    {
        logf_("  reserve 4.5 GiB contiguous: FAILED (%s)", strerror(errno));
        mach_port_deallocate(mach_task_self(), entry);
        return false;
    }
    logf_("  reserve 4.5 GiB contiguous: ok at %p", base);
    bool ok = true;
    for (size_t i = 0; ok && i < sizeof(kViews) / sizeof(kViews[0]); ++i)
    {
        ok = mapView(entry, base + kViews[i].start, kViews[i].end - kViews[i].start + 1, kViews[i].offset);
    }
    if (ok)
    {
        logf_("  all %zu views mapped", sizeof(kViews) / sizeof(kViews[0]));
        ok &= checkAlias(base, 0x82000010, 0x92000010, "xex 0x82.. = 0x92..");
        ok &= checkAlias(base, 0xA0100020, 0x100100020, "physical 0xA0.. = raw");
        ok &= checkAlias(base, 0xC0200040, 0x100200040, "physical 0xC0.. = raw");
        ok &= checkAlias(base, 0x7F000080, 0x100000080, "writeback 0x7F.. = raw");
        logVmInfo("plan A mapped");
        if (commit)
        {
            // Touch 512 MB the way a game fills physical memory.
            const uint64_t commitSize = 0x20000000;
            for (uint64_t off = 0; off < commitSize; off += 16384)
            {
                base[0x100000000ull + off] = (uint8_t)off;
            }
            logVmInfo("plan A after touching 512 MiB physical");
        }
    }
    munmap(base, kArenaSize);
    mach_port_deallocate(mach_task_self(), entry);
    logf_("Plan A: %s", ok ? "WORKS" : "FAILED");
    return ok;
}

// Plan B: 4 GB virtual window and a separate 512 MB physical window.
static bool planB(void)
{
    logf_("Plan B: 4 GiB reservation + separate 512 MiB physical");
    mach_port_t entry = makeEntry(kArenaSize);
    if (entry == MACH_PORT_NULL)
    {
        return false;
    }
    uint8_t* base     = reserve(0x100000000ull);
    uint8_t* physical = reserve(0x20000000ull);
    bool     ok       = base && physical;
    logf_("  reserve 4 GiB: %s, reserve 512 MiB: %s", base ? "ok" : "FAILED", physical ? "ok" : "FAILED");
    for (size_t i = 0; ok && i < sizeof(kViews) / sizeof(kViews[0]); ++i)
    {
        const uint64_t size   = kViews[i].end - kViews[i].start + 1;
        uint8_t*       target = kViews[i].start >= 0x100000000ull ? physical : base + kViews[i].start;
        ok                    = mapView(entry, target, size, kViews[i].offset);
    }
    if (base)
    {
        munmap(base, 0x100000000ull);
    }
    if (physical)
    {
        munmap(physical, 0x20000000ull);
    }
    mach_port_deallocate(mach_task_self(), entry);
    logf_("Plan B: %s", ok ? "WORKS" : "FAILED");
    return ok;
}

static void largestReservation(void)
{
    uint64_t lo = 0, hi = 64ull << 30; // search up to 64 GiB, 64 MiB steps
    const uint64_t step = 64ull << 20;
    while (hi - lo > step)
    {
        uint64_t mid  = lo + ((hi - lo) / 2 / step) * step;
        mid           = mid ? mid : step;
        uint8_t* base = reserve(mid);
        if (base)
        {
            munmap(base, mid);
            lo = mid;
        }
        else
        {
            hi = mid;
        }
    }
    logf_("Largest contiguous PROT_NONE reservation: %.2f GiB", gib(lo));
}

static void runProbe(void)
{
    char model[64] = {};
    size_t len     = sizeof(model);
    sysctlbyname("hw.machine", model, &len, NULL, 0);
    logf_("ReRevved iOS memory probe");
    logf_("device %s, iOS %s, page %d bytes", model, UIDevice.currentDevice.systemVersion.UTF8String, getpagesize());
    logVmInfo("launch");
    // Measured first, before any other big mapping fragments the space.
    bool a = planA(true);
    largestReservation();
    probeShm();
    bool b = planB();
    logVmInfo("end");
    logf_("RESULT: plan A %s, plan B %s", a ? "OK" : "NO", b ? "OK" : "NO");

    NSURL* docs = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
    [gLog writeToURL:[docs URLByAppendingPathComponent:@"memprobe.log"] atomically:YES encoding:NSUTF8StringEncoding
               error:nil];
}

@interface ProbeViewController : UIViewController
@end

@implementation ProbeViewController
- (void)viewDidLoad
{
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;
    UITextView* text          = [[UITextView alloc] initWithFrame:self.view.bounds];
    text.autoresizingMask     = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    text.backgroundColor      = UIColor.blackColor;
    text.textColor            = UIColor.greenColor;
    text.font                 = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    text.editable             = NO;
    text.text                 = gLog;
    text.textContainerInset   = UIEdgeInsetsMake(60, 8, 40, 8);
    [self.view addSubview:text];
}
@end

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property(strong, nonatomic) UIWindow* window;
@end

@implementation AppDelegate
- (BOOL)application:(UIApplication*)application didFinishLaunchingWithOptions:(NSDictionary*)options
{
    self.window                    = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.window.rootViewController = [ProbeViewController new];
    [self.window makeKeyAndVisible];
    return YES;
}
@end

int main(int argc, char* argv[])
{
    @autoreleasepool
    {
        gLog = [NSMutableString new];
        // Before UIKit starts, as the game would reserve guest memory first.
        runProbe();
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
    }
}
