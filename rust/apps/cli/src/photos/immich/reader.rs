//! The optional, pinned Compose adapter has a dedicated read-only role. psql
//! reads its service file from a private mount. No database or Ente secrets
//! are passed in command arguments, or sent to the other service.

use std::{
    collections::HashMap,
    io::{BufRead, BufReader, Write},
    process::{Command, Stdio},
};

use anyhow::{Context, Result, ensure};
use ente_photos::{
    immich::{Centroid, Person, parts},
    scenes::{Scene, encode},
};
use uuid::Uuid;

use super::preview::edges;

fn query(sql: &str, mut row: impl FnMut(&str) -> Result<()>) -> Result<()> {
    let mut psql = Command::new("psql")
        .args(["-X", "-w", "-Atq", "-v", "ON_ERROR_STOP=1"])
        .arg("service=ente_face_reader")
        .env_remove("ENTE_CLI_VAULT_KEY")
        .env_remove("PGPASSWORD")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .context("run the private Immich reader")?;
    // A list of profiles can exceed the length of a command argument.
    let sent = psql
        .stdin
        .take()
        .context("open the reader's input")?
        .write_all(sql.as_bytes());
    let output = psql.stdout.take().context("open the reader's output")?;
    let result = BufReader::new(output)
        .lines()
        .try_for_each(|line| row(&line?));
    let status = psql.wait()?;
    ensure!(
        status.success() && sent.is_ok(),
        "private Immich reader failed, check the prepare-reader container and service file"
    );
    result
}

fn vector(text: Option<&str>) -> Result<Vec<f32>> {
    Ok(serde_json::from_str(text.context("missing vector")?)?)
}

pub(super) fn centroids(library: Uuid) -> Result<HashMap<String, Centroid>> {
    let mut result = HashMap::new();
    let sql = format!(
        "SELECT person, photos, center FROM ente_plus.centroids WHERE library = '{library}';"
    );
    query(&sql, |line| {
        let mut row = line.splitn(3, '|');
        let id = Uuid::parse_str(row.next().context("missing group ID")?)?;
        let photos = row.next().context("missing group size")?.parse()?;
        let center = vector(row.next())?;
        result.insert(id.to_string(), Centroid { photos, center });
        Ok(())
    })?;
    Ok(result)
}

/// What these photos show. Ones which Immich has not described are left out.
pub(super) fn scenes(library: Uuid, photos: &HashMap<Uuid, i64>) -> Result<Vec<(i64, Scene)>> {
    let mut result = Vec::new();
    if photos.is_empty() {
        return Ok(result);
    }
    let ids: Vec<String> = photos.keys().map(Uuid::to_string).collect();
    let sql = format!(
        "SELECT asset, embedding FROM ente_plus.scenes('{library}', '{{{}}}');",
        ids.join(",")
    );
    query(&sql, |line| {
        let (asset, embedding) = line.split_once('|').context("unexpected scene row")?;
        if let Some(&file) = photos.get(&Uuid::parse_str(asset)?) {
            let scene = encode(&vector(Some(embedding))?)
                .context("Immich's smart search uses a model which Ente Plus cannot read")?;
            result.push((file, scene));
        }
        Ok(())
    })?;
    Ok(result)
}

/// Finds out which faces of these profiles belong together more closely. The
/// vectors of one profile are in memory at a time.
pub(super) fn separate(
    library: Uuid,
    people: &mut [&mut Person],
    assets: &HashMap<Uuid, i64>,
) -> Result<()> {
    if people.is_empty() {
        return Ok(());
    }
    let mut by_id: HashMap<String, &mut Person> = people
        .iter_mut()
        .map(|person| (person.source_id.clone(), &mut **person))
        .collect();
    let mut ids = Vec::with_capacity(by_id.len());
    for id in by_id.keys() {
        ids.push(format!("'{}'", Uuid::parse_str(id)?));
    }
    let sql = format!(
        "SELECT person, asset, x1, y1, x2, y2, width, height, embedding FROM ente_plus.faces \
         WHERE library = '{library}' AND person IN ({}) ORDER BY person;",
        ids.join(",")
    );
    let mut current = String::new();
    let mut vectors = HashMap::new();
    let mut finish = |id: &str, vectors: &mut HashMap<(i64, [u32; 4]), Vec<f32>>| {
        if let Some(person) = by_id.get_mut(id) {
            assign(person, vectors);
        }
        vectors.clear();
    };
    query(&sql, |line| {
        let row: Vec<&str> = line.splitn(9, '|').collect();
        let [person, asset, numbers @ .., embedding] = &row[..] else {
            anyhow::bail!("unexpected face row");
        };
        if *person != current {
            finish(&current, &mut vectors);
            (*person).clone_into(&mut current);
        }
        let numbers: Vec<u32> = numbers
            .iter()
            .map(|n| Ok(n.parse::<f64>()?.max(0.) as u32))
            .collect::<Result<_>>()?;
        let &[x1, y1, x2, y2, width, height] = &numbers[..] else {
            anyhow::bail!("unexpected face box");
        };
        let pixels = [x1, y1, x2, y2].map(f64::from);
        if let Some(&file) = assets.get(&Uuid::parse_str(asset)?)
            && let Some(edges) = edges(pixels, width, height)
        {
            vectors.insert((file, edges), vector(Some(embedding))?);
        }
        Ok(())
    })?;
    finish(&current, &mut vectors);
    Ok(())
}

fn assign(person: &mut Person, vectors: &mut HashMap<(i64, [u32; 4]), Vec<f32>>) {
    let (known, found): (Vec<usize>, Vec<Vec<f32>>) = person
        .faces
        .iter()
        .enumerate()
        .filter_map(|(i, face)| Some((i, vectors.remove(&(face.0, face.1))?)))
        .unzip();
    for (index, part) in known.into_iter().zip(parts(&found)) {
        person.faces[index].4 = part;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ente_photos::immich::Face;

    #[test]
    fn parts_follow_the_boxes_and_skip_faces_without_a_vector() {
        let face = |file, left| Face(file, [left, 0, left + 10, 10], 50, 1, 0);
        let mut person: Person = serde_json::from_value(serde_json::json!({
            "sourceId": "a", "name": "", "fileIDs": [1, 2, 3, 4],
            "avatar": "", "avatarMime": "image/jpeg",
        }))
        .unwrap();
        person.faces = vec![
            face(1, 0),
            face(1, 50),
            face(2, 0),
            face(2, 50),
            face(3, 0),
            face(3, 50),
            face(4, 0),
            face(5, 0),
        ];
        let direction = |second: bool| {
            let mut vector = vec![0.0; 512];
            vector[usize::from(second)] = 1.0;
            vector
        };
        let mut vectors = HashMap::new();
        for face in &person.faces[..7] {
            vectors.insert((face.0, face.1), direction(face.1[0] == 50));
        }
        assign(&mut person, &mut vectors);
        let found: Vec<u32> = person.faces.iter().map(|face| face.4).collect();
        assert_eq!(found, [0, 1, 0, 1, 0, 1, 0, 0]);
    }
}
