// CFGregorianDate returned by value (hidden pointer) and passed by value.
typedef struct { int year; signed char month, day, hour, minute; double second; } CFGregorianDate;
extern CFGregorianDate CFAbsoluteTimeGetGregorianDate(double, const void *tz);
extern double CFGregorianDateGetAbsoluteTime(CFGregorianDate, const void *tz);
extern const void *CFTimeZoneCreateWithTimeIntervalFromGMT(const void *, double);

int main(void)
{
	const void *utc = CFTimeZoneCreateWithTimeIntervalFromGMT(0, 0);
	CFGregorianDate d = CFAbsoluteTimeGetGregorianDate(86400.0 * 31 + 3661.25, utc);	// 2001-02-01 01:01:01.25
	if (d.year != 2001 || d.month != 2 || d.day != 1 || d.hour != 1 || d.minute != 1 || d.second != 1.25) return 1;
	double t = CFGregorianDateGetAbsoluteTime(d, utc);
	return t == 86400.0 * 31 + 3661.25 ? 0 : 2;
}
