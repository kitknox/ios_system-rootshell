#ifndef IOS_GETOPT_STATE_H
#define IOS_GETOPT_STATE_H

// Include this after the system headers that declare the process-wide getopt globals.
int *ios_optind_ptr(void);
int *ios_opterr_ptr(void);
int *ios_optopt_ptr(void);
int *ios_optreset_ptr(void);
char **ios_optarg_ptr(void);

#ifndef IOS_GETOPT_NO_REMAP
#define optind (*ios_optind_ptr())
#define opterr (*ios_opterr_ptr())
#define optopt (*ios_optopt_ptr())
#define optreset (*ios_optreset_ptr())
#define optarg (*ios_optarg_ptr())
#endif

#endif
