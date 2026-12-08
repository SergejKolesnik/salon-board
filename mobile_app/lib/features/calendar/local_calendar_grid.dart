import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import 'calendar_models.dart';

const calendarBackground = Color(0xff121214);
const calendarSurface = Color(0xff1e1e22);
const calendarBorder = Color(0xff2e2e36);
const calendarAccent = Color(0xff00c8b4);

/// Adds calendar days rather than elapsed 24-hour periods across DST changes.
DateTime addCalendarDays(DateTime value, int days) =>
    DateTime(value.year, value.month, value.day + days);

class LocalCalendarGrid extends StatefulWidget {
  const LocalCalendarGrid({
    super.key,
    required this.start,
    required this.today,
    required this.dayCount,
    required this.visibleDays,
    required this.appointments,
    required this.breaks,
    required this.onVisibleDay,
    required this.onSlotTap,
    required this.onAppointmentTap,
    required this.onBreakTap,
  });

  final DateTime start;
  final DateTime today;
  final int dayCount;
  final int visibleDays;
  final List<CalendarAppointment> appointments;
  final List<CalendarBreak> breaks;
  final ValueChanged<DateTime> onVisibleDay;
  final void Function(DateTime, TimeOfDay) onSlotTap;
  final ValueChanged<CalendarAppointment> onAppointmentTap;
  final ValueChanged<CalendarBreak> onBreakTap;

  @override
  State<LocalCalendarGrid> createState() => _LocalCalendarGridState();
}

class _LocalCalendarGridState extends State<LocalCalendarGrid> {
  static const _slotHeight = 52.0;
  final _days = ScrollController();
  final _times = ScrollController();
  double _dayWidth = 0;
  int _leftDay = 0;
  bool _adjustingWidth = false;

  @override
  void initState() {
    super.initState();
    _days.addListener(_trackVisibleDay);
  }

  @override
  void dispose() {
    _days.dispose();
    _times.dispose();
    super.dispose();
  }

  void _trackVisibleDay() {
    if (_adjustingWidth || !_days.hasClients || _dayWidth <= 0) return;
    final index = (_days.offset / _dayWidth + 0.01)
        .floor()
        .clamp(0, widget.dayCount - widget.visibleDays)
        .toInt();
    if (index == _leftDay) return;
    _leftDay = index;
    widget.onVisibleDay(addCalendarDays(widget.start, index));
  }

  void _resize(double width) {
    if (_dayWidth == width) return;
    if (_dayWidth != 0) {
      _adjustingWidth = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_days.hasClients) return;
        final position = _days.position;
        _days.jumpTo(
          (_leftDay * _dayWidth).clamp(0, position.maxScrollExtent).toDouble(),
        );
        _adjustingWidth = false;
        _trackVisibleDay();
      });
    }
    _dayWidth = width;
  }

  @override
  Widget build(BuildContext context) {
    final dates = List.generate(
      widget.dayCount,
      (i) => addCalendarDays(widget.start, i),
    );
    final appointmentDates = <String, List<CalendarAppointment>>{};
    final breakDates = <String, List<CalendarBreak>>{};
    var minTime = 9 * 60;
    var maxTime = 18 * 60 + 30;
    void include(int start, int end) {
      if (start >= 0 && start < minTime) minTime = start ~/ 30 * 30;
      final endSlot = ((end + 29) ~/ 30 * 30).clamp(0, 24 * 60).toInt();
      if (endSlot > maxTime) maxTime = endSlot;
    }

    for (final event in widget.appointments) {
      final start = _minuteOfDay(event.startTime);
      if (start == null) continue;
      (appointmentDates[event.date] ??= []).add(event);
      include(start, start + event.durationMin);
    }
    for (final event in widget.breaks) {
      final start = _minuteOfDay(event.startTime);
      final end = _minuteOfDay(event.endTime, allowEndOfDay: true);
      if (start == null || end == null || end <= start) continue;
      (breakDates[event.date] ??= []).add(event);
      include(start, end);
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth / widget.visibleDays;
        _resize(width);
        final days = [
          for (final date in dates)
            (date: date, iso: DateFormat('yyyy-MM-dd').format(date)),
        ];
        return SingleChildScrollView(
          key: const ValueKey('calendar-horizontal-scroll'),
          scrollDirection: Axis.horizontal,
          controller: _days,
          child: SizedBox(
            width: width * days.length,
            child: Column(
              children: [
                Row(
                  children: [
                    for (final day in days)
                      SizedBox(
                        width: width,
                        child: _DayHeader(
                          date: day.date,
                          isToday: DateUtils.isSameDay(day.date, widget.today),
                          count: appointmentDates[day.iso]?.length ?? 0,
                        ),
                      ),
                  ],
                ),
                Expanded(
                  child: SingleChildScrollView(
                    key: const ValueKey('calendar-vertical-scroll'),
                    controller: _times,
                    padding: const EdgeInsets.only(bottom: 76),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        for (final day in days)
                          SizedBox(
                            width: width,
                            child: _DayGrid(
                              key: ValueKey('calendar-day-${day.iso}'),
                              date: day.date,
                              minTime: minTime,
                              maxTime: maxTime,
                              slotHeight: _slotHeight,
                              appointments:
                                  appointmentDates[day.iso] ?? const [],
                              breaks: breakDates[day.iso] ?? const [],
                              onSlotTap: widget.onSlotTap,
                              onAppointmentTap: widget.onAppointmentTap,
                              onBreakTap: widget.onBreakTap,
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _DayHeader extends StatelessWidget {
  const _DayHeader({
    required this.date,
    required this.count,
    required this.isToday,
  });

  final DateTime date;
  final int count;
  final bool isToday;

  static const weekday = ['Пн', 'Вт', 'Ср', 'Чт', 'Пт', 'Сб', 'Нд'];

  @override
  Widget build(BuildContext context) {
    final last = count % 10;
    final tens = count % 100;
    final unit = last == 1 && tens != 11
        ? 'запис'
        : last >= 2 && last <= 4 && (tens < 12 || tens > 14)
        ? 'записи'
        : 'записів';
    return Container(
      key: ValueKey('calendar-header-${DateFormat('yyyy-MM-dd').format(date)}'),
      height:
          72 *
          MediaQuery.textScalerOf(context)
              .scale(1.0)
              .clamp(1.0, 2.0)
              .toDouble(),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: calendarSurface,
        border: Border(
          right: const BorderSide(color: calendarBorder),
          bottom: BorderSide(color: isToday ? calendarAccent : calendarBorder),
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            weekday[date.weekday - 1],
            style: const TextStyle(color: Color(0xffa1a1aa), fontSize: 11),
          ),
          Text(
            '${date.day}',
            style: TextStyle(
              color: isToday ? calendarAccent : const Color(0xffefeff2),
              fontWeight: FontWeight.w800,
              height: 1.08,
              fontSize: 22,
            ),
          ),
          const SizedBox(height: 3),
          if (count > 0)
            DecoratedBox(
              decoration: BoxDecoration(
                color: const Color(0xff163735),
                borderRadius: BorderRadius.circular(30),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                child: Text(
                  '$count $unit',
                  maxLines: 1,
                  style: const TextStyle(
                    color: calendarAccent,
                    fontWeight: FontWeight.w700,
                    fontSize: 10,
                  ),
                ),
              ),
            )
          else
            const SizedBox(height: 15),
        ],
      ),
    );
  }
}

class _DayGrid extends StatelessWidget {
  const _DayGrid({
    super.key,
    required this.date,
    required this.minTime,
    required this.maxTime,
    required this.slotHeight,
    required this.appointments,
    required this.breaks,
    required this.onSlotTap,
    required this.onAppointmentTap,
    required this.onBreakTap,
  });

  final DateTime date;
  final int minTime;
  final int maxTime;
  final double slotHeight;
  final List<CalendarAppointment> appointments;
  final List<CalendarBreak> breaks;
  final void Function(DateTime, TimeOfDay) onSlotTap;
  final ValueChanged<CalendarAppointment> onAppointmentTap;
  final ValueChanged<CalendarBreak> onBreakTap;

  @override
  Widget build(BuildContext context) {
    final events = <_GridEvent>[
      for (final appt in appointments)
        _GridEvent(
          start: _minuteOfDay(appt.startTime)!,
          end: _minuteOfDay(appt.startTime)! + appt.durationMin,
          title: appt.clientName,
          subtitle: appt.service,
          duration: '${appt.durationMin} хв',
          pending: appt.isPending,
          problem: appt.syncError != null || appt.hasServerConflict,
          muted: appt.status == 'cancelled' || appt.status == 'no_show',
          onTap: () => onAppointmentTap(appt),
        ),
      for (final item in breaks)
        _GridEvent(
          start: _minuteOfDay(item.startTime)!,
          end: _minuteOfDay(item.endTime, allowEndOfDay: true)!,
          title: item.label,
          subtitle: 'Зайнятий час',
          pending: item.isPending,
          problem: item.syncError != null || item.hasServerConflict,
          muted: true,
          onTap: () => onBreakTap(item),
        ),
    ]..sort((a, b) => a.start.compareTo(b.start));
    final positioned = _placeEvents(events);
    final iso = DateFormat('yyyy-MM-dd').format(date);
    final height = (maxTime - minTime) / 30 * slotHeight;
    return DecoratedBox(
      decoration: const BoxDecoration(
        border: Border(right: BorderSide(color: calendarBorder)),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final timeGutter = constraints.maxWidth < 90
              ? constraints.maxWidth / 3
              : 36.0;
          final available = constraints.maxWidth - timeGutter;
          return SizedBox(
            height: height,
            child: Stack(
              children: [
                Column(
                  children: [
                    for (var minute = minTime; minute < maxTime; minute += 30)
                      SizedBox(
                        height: slotHeight,
                        child: Material(
                          color: Colors.transparent,
                          child: InkWell(
                            key: ValueKey(
                              'calendar-slot-$iso-${_timeLabel(minute)}',
                            ),
                            onTap: () => onSlotTap(
                              date,
                              TimeOfDay(
                                hour: minute ~/ 60,
                                minute: minute % 60,
                              ),
                            ),
                            child: DecoratedBox(
                              decoration: const BoxDecoration(
                                border: Border(
                                  bottom: BorderSide(color: calendarBorder),
                                ),
                              ),
                              child: Align(
                                alignment: Alignment.topLeft,
                                child: Padding(
                                  padding: const EdgeInsets.only(
                                    left: 3,
                                    top: 6,
                                  ),
                                  child: Text(
                                    _timeLabel(minute),
                                    style: const TextStyle(
                                      fontSize: 9,
                                      color: Color(0xffa1a1aa),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
                for (final placement in positioned)
                  Positioned(
                    top:
                        (placement.event.start - minTime) / 30 * slotHeight + 2,
                    left:
                        timeGutter +
                        available / placement.lanes * placement.lane,
                    width: (available / placement.lanes - 3)
                        .clamp(0, available)
                        .toDouble(),
                    height:
                        ((placement.event.end.clamp(0, maxTime) -
                                        placement.event.start) /
                                    30 *
                                    slotHeight -
                                4)
                            .clamp(23, height)
                            .toDouble(),
                    child: _EventCard(event: placement.event),
                  ),
              ],
            ),
          );
        },
      ),
    );
  }
}

/// Each overlapping run gets several lanes rather than hiding a pending or
/// existing appointment behind the last painted card.
List<({_GridEvent event, int lane, int lanes})> _placeEvents(
  List<_GridEvent> events,
) {
  final result = <({_GridEvent event, int lane, int lanes})>[];
  var group = <({_GridEvent event, int lane})>[];
  var laneEnds = <int>[];
  void flush() {
    for (final item in group) {
      result.add((event: item.event, lane: item.lane, lanes: laneEnds.length));
    }
    group = [];
    laneEnds = [];
  }

  for (final event in events) {
    final end = event.end > event.start ? event.end : event.start + 1;
    if (laneEnds.isNotEmpty && laneEnds.every((item) => item <= event.start)) {
      flush();
    }
    var lane = laneEnds.indexWhere((item) => item <= event.start);
    if (lane < 0) {
      lane = laneEnds.length;
      laneEnds.add(end);
    } else {
      laneEnds[lane] = end;
    }
    group.add((event: event, lane: lane));
  }
  flush();
  return result;
}

class _GridEvent {
  const _GridEvent({
    required this.start,
    required this.end,
    required this.title,
    required this.subtitle,
    required this.onTap,
    required this.pending,
    required this.problem,
    required this.muted,
    this.duration,
  });

  final int start;
  final int end;
  final String title;
  final String subtitle;
  final String? duration;
  final bool pending;
  final bool problem;
  final bool muted;
  final VoidCallback onTap;
}

class _EventCard extends StatelessWidget {
  const _EventCard({required this.event});

  final _GridEvent event;

  @override
  Widget build(BuildContext context) {
    final accent = event.problem
        ? const Color(0xfffb8585)
        : event.muted
        ? const Color(0xffb2b2bc)
        : calendarAccent;
    final background = event.problem
        ? const Color(0xff422a2d)
        : event.muted
        ? const Color(0xff303036)
        : const Color(0xff153735);
    final accessibility = [
      _timeLabel(event.start),
      event.title,
      event.subtitle,
      event.duration,
      if (event.problem) 'Потрібна увага',
      if (event.pending) 'Очікує синхронізації',
    ].whereType<String>().join(', ');
    return Semantics(
      button: true,
      label: accessibility,
      onTap: event.onTap,
      excludeSemantics: true,
      child: Material(
        borderRadius: BorderRadius.circular(5),
        color: background,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: event.onTap,
          child: DecoratedBox(
            decoration: BoxDecoration(
              border: Border(left: BorderSide(color: accent, width: 3)),
            ),
            child: LayoutBuilder(
              builder: (context, constraints) {
                String firstLine(String value) => value.replaceAll('\n', ' ');
                return Padding(
                  padding: const EdgeInsets.fromLTRB(5, 2, 2, 2),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              firstLine(event.title),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              textScaler: const TextScaler.linear(1.1),
                              style: TextStyle(
                                fontSize: 11,
                                color: accent,
                                fontWeight: FontWeight.w700,
                                height: 1,
                              ),
                            ),
                          ),
                          if ((event.pending || event.problem) &&
                              constraints.maxWidth >= 45)
                            Icon(
                              event.problem
                                  ? Icons.warning_amber
                                  : Icons.cloud_upload_outlined,
                              color: accent,
                              size: 12,
                            ),
                        ],
                      ),
                      if (constraints.maxHeight >= 38)
                        Text(
                          firstLine(event.subtitle),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Color(0xffd0d0d8),
                            fontSize: 10,
                          ),
                        ),
                      if (event.duration != null && constraints.maxHeight >= 52)
                        Text(
                          event.duration!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Color(0xffa1a1aa),
                            fontSize: 9,
                          ),
                        ),
                    ],
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

String _timeLabel(int minute) =>
    '${(minute ~/ 60).toString().padLeft(2, '0')}:${(minute % 60).toString().padLeft(2, '0')}';

int? _minuteOfDay(String value, {bool allowEndOfDay = false}) {
  final pieces = value.split(':');
  if (pieces.length < 2) return null;
  final hours = int.tryParse(pieces[0]);
  final minutes = int.tryParse(pieces[1]);
  if (allowEndOfDay && hours == 24 && minutes == 0) return 24 * 60;
  if (hours == null ||
      minutes == null ||
      hours < 0 ||
      hours > 23 ||
      minutes < 0 ||
      minutes > 59) {
    return null;
  }
  return hours * 60 + minutes;
}
