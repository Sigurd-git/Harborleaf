#include <CoreServices/CoreServices.h>
#include <sys/attr.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

/* Read-only metadata probe. No volume enumeration or folder creation. */
int main(int argc, char **argv) {
    if (argc != 2 || (strncmp(argv[1], "/private/tmp/cloudmount-trash-probe-", 35) &&
                      strncmp(argv[1], "/tmp/cloudmount-trash-probe-", 27))) return 2;
    struct attrlist requested = { .bitmapcount = ATTR_BIT_MAP_COUNT,
        .volattr = ATTR_VOL_INFO | ATTR_VOL_CAPABILITIES };
    struct __attribute__((packed)) { uint32_t length; vol_capabilities_attr_t caps; } reply;
    memset(&reply, 0, sizeof(reply));
    int capstatus = getattrlist(argv[1], &requested, &reply, sizeof(reply), 0);
    FSRef root;
    FSCatalogInfo catalog;
    GetVolParmsInfoBuffer parms;
    memset(&catalog, 0, sizeof(catalog));
    memset(&parms, 0, sizeof(parms));
    OSStatus pathstatus = FSPathMakeRef((const UInt8 *)argv[1], &root, NULL);
    OSStatus catstatus = pathstatus == noErr ? FSGetCatalogInfo(&root, kFSCatInfoVolume, &catalog, NULL, NULL, NULL) : pathstatus;
    OSStatus parmstatus = catstatus == noErr ? FSGetVolumeParms(catalog.volume, &parms, sizeof(parms)) : catstatus;
    FSRef trash;
    OSStatus trashstatus = catstatus == noErr ? FSFindFolder(catalog.volume, kTrashFolderType, false, &trash) : catstatus;
    printf("{\"getattrlist\":%d,\"caps\":[%u,%u,%u,%u],\"valid\":[%u,%u,%u,%u],\"FSPathMakeRef\":%d,\"FSGetCatalogInfo\":%d,\"FSGetVolumeParms\":%d,\"vMAttrib\":%u,\"vMExtendedAttributes\":%u,\"FSFindFolderTrash\":%d}\n",
        capstatus, reply.caps.capabilities[0], reply.caps.capabilities[1], reply.caps.capabilities[2], reply.caps.capabilities[3],
        reply.caps.valid[0], reply.caps.valid[1], reply.caps.valid[2], reply.caps.valid[3],
        (int)pathstatus, (int)catstatus, (int)parmstatus, (unsigned)parms.vMAttrib, (unsigned)parms.vMExtendedAttributes, (int)trashstatus);
    return 0;
}
