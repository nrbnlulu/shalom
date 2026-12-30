// ignore_for_file: constant_identifier_names, non_constant_identifier_names, unused_import, camel_case_types, unnecessary_this, unnecessary_non_null_assertion, depend_on_referenced_packages, empty_statements, annotate_overrides, no_leading_underscores_for_local_identifiers, unnecessary_cast, camel_case_extensions
// GENERATED CODE - DO NOT MODIFY BY HAND
// Fragment: DogFrag

import "../../graphql/__graphql__/schema.shalom.dart";
import 'package:shalom/shalom.dart' as shalom_core;
import 'package:collection/collection.dart';

import 'dart:async' show Stream;
import 'package:flutter/widgets.dart';
import 'package:shalom_flutter/shalom_flutter.dart';

// ------------ fragment widget API -------------

extension type DogFragRef.fromInput(shalom_core.ObservedRefInput _inner) {
  static const String fragmentName = 'DogFrag';

  static DogFragRef fromEntityKey(String entityKey) {
    return DogFragRef.fromInput(
      shalom_core.ObservedRefInput(
        observableId: fragmentName,
        anchor: entityKey,
      ),
    );
  }

  static DogFragRef fromId(String id) =>
      fromEntityKey(DogFragData.entityKey(id));

  shalom_core.ObservedRefInput get toInput => _inner;
  String get anchor => _inner.anchor;
  shalom_core.JsonObject toJson() => {
    '__shalom_observed_ref': {
      'observable_id': _inner.observableId,
      'anchor': _inner.anchor,
    },
  };
  shalom_core.ShalomJsonValue toShalomValue() => shalom_core.shalomJsonObject({
    '__shalom_observed_ref': shalom_core.shalomJsonObject({
      'observable_id': shalom_core.shalomJsonValue(_inner.observableId),
      'anchor': shalom_core.shalomJsonValue(_inner.anchor),
    }),
  });

  /// Reads the entity this ref points to through [cache], decoding it as
  /// [DogFragData]. Returns `null` when absent or incomplete.
  Future<DogFragData?> readFrom(shalom_core.CacheProxy cache) async {
    return await cache.readFragment<DogFragData>(
      fragmentName: fragmentName,
      entityKey: anchor,
      decoder: DogFragData.fromShalomValue,
      jsonDecoder: DogFragData.fromCache,
    );
  }

  /// Deletes the entity this ref points to from [cache].
  Future<bool> deleteFrom(shalom_core.CacheProxy cache) => cache.delete(
    anchor.contains(':') ? anchor.substring(anchor.indexOf(':') + 1) : anchor,
  );

  Stream<shalom_core.GraphQLResponse<DogFragData>> observe(
    shalom_core.ShalomRuntimeClient client,
  ) {
    return client.subscribeToFragment<DogFragData>(
      ref: _inner,
      decoder: DogFragData.fromShalomValue,
      jsonDecoder: DogFragData.fromCache,
    );
  }
}

abstract class DogFrag {
  String get breed;
  String get id;
  String get name;

  shalom_core.JsonObject toJson();
  shalom_core.ShalomJsonValue toShalomValue();
}

final class DogFragData implements DogFrag, shalom_core.FragmentInterface {
  final String breed;
  final String id;
  final String name;

  const DogFragData({
    required this.breed,
    required this.id,
    required this.name,
  });

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is DogFragData &&
          breed == other.breed &&
          id == other.id &&
          name == other.name);

  @override
  int get hashCode => Object.hashAll([breed, id, name]);

  @override
  String fragment$Name() => 'DogFrag';

  @override
  String entity$Type() => 'Dog';

  @override
  String entity$Id() => this.id;

  /// The normalized cache key for the entity identified by [id], e.g.
  /// `'Dog:123'`.
  static String entityKey(String id) => 'Dog:$id';

  /// Deletes the entity identified by [id] from [cache].
  static Future<bool> deleteFrom(shalom_core.CacheProxy cache, String id) {
    return cache.delete(id);
  }

  static DogFragData fromCache(shalom_core.JsonObject data) {
    final String breed$value = data['breed'] as String;
    final String id$value = data['id'] as String;
    final String name$value = data['name'] as String;
    return DogFragData(breed: breed$value, id: id$value, name: name$value);
  }

  static DogFragData fromShalomValue(shalom_core.ShalomJsonValue data) {
    final shalom_core.ShalomJsonValue? breed$raw = data.field('breed');
    final String breed$value = breed$raw!.stringValue;
    final shalom_core.ShalomJsonValue? id$raw = data.field('id');
    final String id$value = id$raw!.stringValue;
    final shalom_core.ShalomJsonValue? name$raw = data.field('name');
    final String name$value = name$raw!.stringValue;
    return DogFragData(breed: breed$value, id: id$value, name: name$value);
  }

  shalom_core.JsonObject toJson() {
    return {'breed': this.breed, 'id': this.id, 'name': this.name};
  }

  @override
  shalom_core.ShalomJsonValue toShalomValue() => shalom_core.shalomJsonObject({
    'breed': shalom_core.shalomJsonValue(this.breed!),

    'id': shalom_core.shalomJsonValue(this.id!),

    'name': shalom_core.shalomJsonValue(this.name!),
  });
}

abstract class $DogFrag extends StatelessWidget
    with ShalomDataBuilders<DogFragData> {
  final DogFragRef ref;
  const $DogFrag({super.key, required this.ref});

  Widget buildData(BuildContext context, DogFragData data);
  Widget buildLoading(BuildContext context) => const SizedBox.shrink();
  Widget buildError(BuildContext context, Object error) => ErrorWidget(error);

  @override
  Widget build(BuildContext context) {
    return DogFragScope.state(ref: ref, builder: buildState);
  }
}

class DogFragScope extends StatelessWidget {
  final DogFragRef ref;
  final ShalomDataWidgetBuilder<DogFragData> builder;
  final WidgetBuilder? loadingBuilder;
  final ShalomErrorBuilder? errorBuilder;
  final ShalomStateWidgetBuilder<DogFragData>? stateBuilder;

  const DogFragScope({
    super.key,
    required this.ref,
    required this.builder,
    this.loadingBuilder,
    this.errorBuilder,
  }) : stateBuilder = null;

  /// Builds every state with [builder]: loading, data, a failure with or
  /// without data, and what was held for the previous [ref] while the new
  /// one loads. The other three builders are then not called.
  const DogFragScope.state({
    super.key,
    required this.ref,
    required ShalomStateWidgetBuilder<DogFragData> builder,
  }) : stateBuilder = builder,
       builder = _unused$,
       loadingBuilder = null,
       errorBuilder = null;

  static Widget _unused$(BuildContext context, Object? data) =>
      const SizedBox.shrink();

  @override
  Widget build(BuildContext context) {
    final stateBuilder = this.stateBuilder;
    if (stateBuilder != null) {
      return ShalomDataScope<DogFragData>.state(
        identity: ref.toInput,
        observe: (client) => ref.observe(client),
        builder: stateBuilder,
      );
    }
    return ShalomDataScope<DogFragData>(
      identity: ref.toInput,
      observe: (client) => ref.observe(client),
      loadingBuilder: loadingBuilder,
      errorBuilder: errorBuilder,
      builder: builder,
    );
  }
}

// ------------ END fragment widget API -------------
